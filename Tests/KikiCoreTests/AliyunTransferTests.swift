import Foundation
import Testing
@testable import KikiDownloader

private final class AliyunTransferMockProtocol: URLProtocol {
    private static let counterLock = NSLock()
    private static var sessionCount = 0
    private static var deleteCounts: [String: Int] = [:]

    static func resetSessionCount() {
        counterLock.lock()
        defer { counterLock.unlock() }
        sessionCount = 0
    }

    static func currentSessionCount() -> Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return sessionCount
    }

    static func deleteCount(for mode: String) -> Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return deleteCounts[mode, default: 0]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let mode = request.value(forHTTPHeaderField: "X-Test-Mode")
        if url.path == "/v2/recyclebin/trash", let mode {
            Self.counterLock.lock()
            Self.deleteCounts[mode, default: 0] += 1
            Self.counterLock.unlock()
        }
        let isShareRequest = ["/v2/share_link/get_share_token", "/adrive/v2/file/list_by_share"].contains(url.path)
        let validIdentity = isShareRequest
            ? request.value(forHTTPHeaderField: "Authorization") == nil
            : ["Bearer test-token", "Bearer renewed-token"].contains(request.value(forHTTPHeaderField: "Authorization") ?? "")
                && request.value(forHTTPHeaderField: "X-Device-Id") == "device"
                && request.value(forHTTPHeaderField: "X-Signature")?.count == 130
        let validHost = url.host == "api.aliyundrive.com" ||
            (url.host == "bj29.api.aliyunpds.com" && url.path == "/v2/file/get_download_url")
        let valid = validHost && request.httpMethod == "POST"
            && validIdentity && request.value(forHTTPHeaderField: "Cookie") == nil
        var status = valid ? 200 : 400
        let payload: [String: Any]
        switch url.path {
        case "/v2/share_link/get_share_token":
            if body?["share_id"] as? String != "abc123" || body?["share_pwd"] as? String != "1234" { status = 400 }
            payload = ["share_token": "share-token"]
        case "/adrive/v2/file/list_by_share":
            if body?["share_id"] as? String != "abc123" || body?["parent_file_id"] as? String != "root"
                || request.value(forHTTPHeaderField: "x-share-token") != "share-token" { status = 400 }
            payload = ["items": [["file_id": "source", "name": "file", "type": "file", "size": 7,
                                  "content_hash": "040F06FD774092478D450774F5BA30C5DA78ACC8",
                                  "content_hash_name": "sha1"]]]
        case "/users/v1/users/device/create_session":
            if mode == "renew-session", request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token" {
                status = 401
            }
            if mode == "concurrent" {
                Self.counterLock.lock()
                Self.sessionCount += 1
                Self.counterLock.unlock()
                Thread.sleep(forTimeInterval: 0.05)
            }
            if (body?["pubKey"] as? String)?.count != 130 { status = 400 }
            payload = ["result": true]
        case "/adrive/v2/file/createWithFolders":
            let name = body?["name"] as? String ?? ""
            if body?["drive_id"] as? String != "drive" || body?["parent_file_id"] as? String != "root"
                || body?["type"] as? String != "folder" || body?["check_name_mode"] as? String != "refuse"
                || !name.hasPrefix("Kiki-") { status = 400 }
            payload = ["file_id": "folder"]
        case "/adrive/v3/file/list":
            if body?["drive_id"] as? String != "drive" || body?["parent_file_id"] as? String != "root" {
                status = 400
            }
            let marker = body?["marker"] as? String
            if mode == "repeat" {
                payload = ["items": [], "next_marker": "same"]
            } else if marker == "" {
                payload = ["items": [["file_id": "dir", "name": "dir", "type": "folder"]],
                           "next_marker": "next"]
            } else {
                payload = ["items": [["file_id": "file", "name": "file", "type": "file", "size": 7,
                                      "content_hash": "040F06FD774092478D450774F5BA30C5DA78ACC8",
                                      "content_hash_name": "sha1"]],
                           "next_marker": ""]
            }
        case "/v2/databox/get_personal_info":
            payload = ["personal_space_info": ["used_size": 5, "total_size": 10]]
        case "/v2/file/get_download_url":
            if body?["drive_id"] as? String != "drive" || body?["file_id"] as? String != "copy" { status = 400 }
            if mode == "unauthorized" { status = 401 }
            if mode == "forbidden" { status = 403 }
            if mode == "renew", request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token" {
                status = 401
            }
            if mode == "pds" && url.host == "api.aliyundrive.com" {
                payload = [:]
            } else if mode == "bad-url" {
                payload = ["url": "http://download.example.test/file"]
            } else if mode == "no-url" {
                payload = [:]
            } else {
                payload = ["url": "https://download.example.test/file"]
            }
        case "/v2/recyclebin/trash":
            if body?["drive_id"] as? String != "drive" || body?["file_id"] as? String != "copy" { status = 400 }
            if mode == "delete-no-content" { status = 204 }
            if mode == "delete-unauthorized" { status = 401 }
            if mode == "delete-missing" {
                status = 404
                payload = ["code": "NotFound.FileId", "message": "private-file-id"]
            } else {
                payload = mode == "delete-failure" ? ["code": "Rejected"] : [:]
            }
        case "/adrive/v4/batch":
            if mode == "unsafe-401" { status = 401 }
            if request.value(forHTTPHeaderField: "x-share-token") != "share-token" { status = 400 }
            let requests = body?["requests"] as? [[String: Any]]
            let copy = requests?.first?["body"] as? [String: Any]
            if body?["resource"] as? String != "file" || requests?.count != 1
                || requests?.first?["url"] as? String != "/file/copy"
                || !["share", "abc123"].contains(copy?["share_id"] as? String ?? "")
                || copy?["file_id"] as? String != "source"
                || copy?["to_drive_id"] as? String != "drive"
                || copy?["to_parent_file_id"] as? String != "folder" {
                status = 400
            }
            if mode == "missing" {
                payload = ["responses": [["id": "0", "status": 200, "body": [:]]]]
            } else if mode == "pending" {
                payload = ["responses": [["id": "0", "status": 200, "body": ["async_task_id": "task"]]]]
            } else if mode == "source-id" || mode == "folder-id" {
                payload = ["responses": [["id": "0", "status": 200,
                                          "body": ["file_id": mode == "source-id" ? "source" : "folder"]]]]
            } else {
                payload = ["responses": [["id": "0", "status": 200, "body": ["file_id": "copy"]]]]
            }
        case "/v2/async_task/get":
            if mode == "missing" {
                payload = ["state": "succeed"]
            } else {
                let id = mode == "source-id" ? "source" : mode == "folder-id" ? "folder" : "copy"
                payload = ["state": "succeed", "file_id": id]
            }
        default:
            status = 404
            payload = [:]
        }
        data = try! JSONSerialization.data(withJSONObject: payload)
        if url.path == "/v2/recyclebin/trash",
           mode == "delete-no-content" || mode == "delete-empty-response" {
            data = Data()
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite
struct AliyunTransferTests {
    private func client(_ mode: String = "", domainID: String? = nil,
                        renew: @escaping (String, String) async throws -> CloudAccount = {
                            try await AliyunRenewal.renewCurrent(accountID: $0, previousToken: $1)
                        }) throws -> AliyunTransferClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AliyunTransferMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        let account = AliyunLoginResult(userID: "user", name: "name", accessToken: "test-token",
                                        defaultDriveID: "drive", resourceDriveID: "drive", domainID: domainID)
        return try AliyunTransferClient(account: account, deviceID: "device",
                                        privateKey: Data(repeating: 0, count: 31) + Data([1]),
                                        configuration: configuration, renewCredential: renew)
    }

    @Test(arguments: [("unauthorized", "401"), ("forbidden", "403")])
    func reportsRejectedStatusWithoutLeakingResponse(mode: String, status: String) async throws {
        let client = try client(mode)
        do {
            _ = try await client.storedLink(fileID: "copy")
            Issue.record("Expected request rejection")
        } catch {
            #expect(error.localizedDescription.contains("HTTP \(status)"))
            #expect(!error.localizedDescription.contains("test-token"))
        }
    }

    @Test
    func retriesSafeReadAfterRenewalButNotMutation() async throws {
        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        let renew: (String, String) async throws -> CloudAccount = { id, token in
            await counter.increment()
            guard id == "aliyun:user", token == "test-token" else { throw CloudError.invalidResponse }
            let credential = AliyunCredential(userID: "user", accessToken: "renewed-token",
                                              defaultDriveID: "drive", resourceDriveID: "drive",
                                              domainID: nil, deviceID: "device",
                                              devicePrivateKey: Data(repeating: 0, count: 31) + Data([1]))
            return CloudAccount(id: id, name: "name", cookies: [], provider: .aliyun, aliyunCredential: credential)
        }
        let safe = try client("renew", renew: renew)
        #expect(try await safe.storedLink(fileID: "copy").host == "download.example.test")
        #expect(await counter.count == 1)
        let session = try client("renew-session", renew: renew)
        #expect(try await session.storedLink(fileID: "copy").host == "download.example.test")
        #expect(await counter.count == 2)
        let mutation = try client("unsafe-401", renew: renew)
        await #expect(throws: (any Error).self) {
            try await mutation.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                      driveID: "drive", directoryID: "folder")
        }
        #expect(await counter.count == 2)
    }

    @Test
    func refusesRenewedCredentialsForAnotherAccount() async throws {
        let client = try client("renew", renew: { _, _ in
            let credential = AliyunCredential(userID: "other", accessToken: "renewed-token",
                                              defaultDriveID: "drive", resourceDriveID: "drive",
                                              domainID: nil, deviceID: "device",
                                              devicePrivateKey: Data(repeating: 0, count: 31) + Data([1]))
            return CloudAccount(id: "aliyun:other", name: "other", cookies: [],
                                provider: .aliyun, aliyunCredential: credential)
        })
        do {
            _ = try await client.storedLink(fileID: "copy")
            Issue.record("不应使用其他账号的凭证")
        } catch {
            #expect(error.localizedDescription.contains("不匹配"))
        }
    }

    @Test
    func handlesImmediateAndAsynchronousResults() async throws {
        let immediate = try client()
        let copied = try await immediate.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                                driveID: "drive", directoryID: "folder")
        guard case .copied(let id) = copied else {
            Issue.record("Expected an immediate copied file ID")
            return
        }
        #expect(id == "copy")
        let pendingClient = try client("pending")
        let pending = try await pendingClient.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                                    driveID: "drive", directoryID: "folder")
        guard case .pending(let task) = pending else {
            Issue.record("Expected an asynchronous task ID")
            return
        }
        let completed = try await pendingClient.result(taskID: task, sourceID: "source", directoryID: "folder")
        guard case .copied(let result) = completed else {
            Issue.record("Expected a copied file ID")
            return
        }
        #expect(result == "copy")
    }

    @Test
    func neverGuessesMissingCopiedFile() async throws {
        let client = try client("missing")
        await #expect(throws: (any Error).self) {
            try await client.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                    driveID: "drive", directoryID: "folder")
        }
        await #expect(throws: (any Error).self) {
            try await client.result(taskID: "task", sourceID: "source", directoryID: "folder")
        }
    }

    @Test
    func refusesRootAsTransferDestination() async throws {
        let client = try client()
        await #expect(throws: (any Error).self) {
            try await client.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                    driveID: "drive", directoryID: "root")
        }
    }

    @Test(arguments: ["source-id", "folder-id"])
    func rejectsSourceOrFolderAsCopiedFile(mode: String) async throws {
        let client = try client(mode)
        await #expect(throws: (any Error).self) {
            try await client.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                    driveID: "drive", directoryID: "folder")
        }
        await #expect(throws: (any Error).self) {
            try await client.result(taskID: "task", sourceID: "source", directoryID: "folder")
        }
    }

    @Test
    func managesOwnDriveAndCopy() async throws {
        let client = try client()
        let folder = try await client.createTemporaryDirectory(name: "Kiki-00000000-0000-0000-0000-000000000001")
        #expect(folder == "folder")
        let entries = try await client.listDrive(directory: "0")
        #expect(entries.map(\.id) == ["dir", "file"])
        #expect(entries[0].isDirectory)
        #expect(entries[1].contentHashes == [ContentHash.parse(
            "040f06fd774092478d450774f5ba30c5da78acc8", algorithm: .sha1)].compactMap { $0 })
        let capacity = try await client.capacity()
        #expect(capacity.used == 5 && capacity.total == 10)
        let link = try await client.storedLink(fileID: "copy")
        #expect(link.host == "download.example.test")
        try await client.deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
    }

    @Test
    func missingCopyRequiresInspectionWithoutRepeatedDeletion() async throws {
        let mode = "delete-missing"
        let before = AliyunTransferMockProtocol.deleteCount(for: mode)
        do {
            try await client(mode).deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
            Issue.record("找不到副本不应自动确认清理成功")
        } catch {
            #expect(error.localizedDescription.contains("确认已清理"))
            #expect(!error.localizedDescription.contains("private-file-id"))
        }
        #expect(AliyunTransferMockProtocol.deleteCount(for: mode) == before + 1)
    }

    @Test
    func acceptsNoContentDeletionWithoutRepeatingIt() async throws {
        let mode = "delete-no-content"
        let before = AliyunTransferMockProtocol.deleteCount(for: mode)
        try await client(mode).deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
        #expect(AliyunTransferMockProtocol.deleteCount(for: mode) == before + 1)
    }

    @Test
    func reportsAmbiguousDeletionWithoutRepeatingIt() async throws {
        let mode = "delete-empty-response"
        let before = AliyunTransferMockProtocol.deleteCount(for: mode)
        do {
            try await client(mode).deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
            Issue.record("无法解析的清理响应不应标记为成功")
        } catch {
            #expect(error.localizedDescription.contains("结果无法确认"))
        }
        #expect(AliyunTransferMockProtocol.deleteCount(for: mode) == before + 1)
    }

    @Test
    func doesNotRetryDeletionAfter401() async throws {
        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        let mode = "delete-unauthorized"
        let before = AliyunTransferMockProtocol.deleteCount(for: mode)
        let client = try client(mode, renew: { _, _ in
            await counter.increment()
            throw CloudError.invalidResponse
        })
        do {
            try await client.deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
            Issue.record("401 应提示登录失效")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 401"))
        }
        #expect(await counter.count == 0)
        #expect(AliyunTransferMockProtocol.deleteCount(for: mode) == before + 1)
    }

    @Test
    func rejectsUnsafeOrUnconfirmedOperations() async throws {
        let client = try client()
        await #expect(throws: (any Error).self) {
            try await client.createTemporaryDirectory(name: "personal")
        }
        await #expect(throws: (any Error).self) {
            try await client.submit(shareID: "share", shareToken: "share-token", fileID: "source",
                                    driveID: "other-drive", directoryID: "folder")
        }
        await #expect(throws: (any Error).self) {
            try await client.deleteCopy(fileID: "source", sourceID: "source", directoryID: "folder")
        }
        await #expect(throws: (any Error).self) {
            try await client.deleteCopy(fileID: "folder", sourceID: "source", directoryID: "folder")
        }
        let deletionFailure = try self.client("delete-failure")
        await #expect(throws: (any Error).self) {
            try await deletionFailure.deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
        }
    }

    @Test(arguments: ["bad-url", "no-url"])
    func rejectsUnavailableOrInsecureDownloadURL(mode: String) async throws {
        let client = try client(mode)
        await #expect(throws: (any Error).self) {
            try await client.storedLink(fileID: "copy")
        }
    }

    @Test
    func fallsBackOnlyToValidatedPDSRegion() async throws {
        let valid = try client("pds", domainID: "bj29")
        let url = try await valid.storedLink(fileID: "copy")
        #expect(url.host == "download.example.test")
        let invalid = try client("pds", domainID: "evil.example")
        await #expect(throws: (any Error).self) {
            try await invalid.storedLink(fileID: "copy")
        }
    }

    @Test
    func rejectsRepeatedDriveMarker() async throws {
        let client = try client("repeat")
        await #expect(throws: (any Error).self) {
            try await client.listDrive(directory: "0")
        }
    }

    @Test
    func concurrentRequestsShareDeviceRegistration() async throws {
        AliyunTransferMockProtocol.resetSessionCount()
        let client = try client("concurrent")
        async let first = client.capacity()
        async let second = client.listDrive(directory: "0")
        let (_, entries) = try await (first, second)
        #expect(entries.count == 2)
        #expect(AliyunTransferMockProtocol.currentSessionCount() == 1)
    }

    @Test
    func providerConnectsShareTransferAndCleanup() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AliyunTransferMockProtocol.self]
        let credential = AliyunCredential(userID: "user", accessToken: "test-token", defaultDriveID: "drive",
                                          resourceDriveID: "drive", domainID: nil, deviceID: "device",
                                          devicePrivateKey: Data(repeating: 0, count: 31) + Data([1]))
        let account = CloudAccount(id: "aliyun:user", name: "name", cookies: [], provider: .aliyun,
                                   aliyunCredential: credential)
        let service = try CloudProviders.service(account: account, configuration: configuration)
        let reference = try CloudShareReference(input: "https://www.alipan.com/s/abc123", passcode: "1234")
        #expect(reference.cloud == .aliyun)
        let source = try await service.source(share: reference, directory: "0", fileID: "source")
        let folder = try await service.createTemporaryDirectory(name: "Kiki-00000000-0000-0000-0000-000000000001")
        let task = try await service.beginTransfer(source: source, directoryID: folder)
        let copy = try await service.transferResult(taskID: task)
        #expect(copy == "copy")
        let link = try await service.storedLink(fileID: copy)
        #expect(link.host == "download.example.test")
        try await service.deleteCopy(fileID: copy, sourceID: "source", directoryID: folder)
        await #expect(throws: (any Error).self) {
            try await service.deleteCopy(fileID: copy, sourceID: "source", directoryID: nil)
        }
    }
}
