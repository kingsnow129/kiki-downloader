import Foundation
import Testing
@testable import KikiDownloader

private final class PikPakMockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]

    private static func nextCount(_ id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        counts[id, default: 0] += 1
        return counts[id]!
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url else { throw CloudError.invalidResponse }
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
            let body = data.isEmpty ? nil : try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let mode = request.value(forHTTPHeaderField: "X-Test-Mode") ?? ""
            let folderName = request.value(forHTTPHeaderField: "X-Test-Folder") ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization")
            guard request.value(forHTTPHeaderField: "Cookie") == nil,
                  request.value(forHTTPHeaderField: "X-Client-Id") == PikPakDriveService.webClientID else {
                throw CloudError.invalidResponse
            }
            let responseBody: [String: Any]
            var status = 200
            switch (url.host, url.path) {
            case ("user.mypikpak.com", "/v1/user/me"):
                guard auth == "Bearer test-access" else { throw CloudError.invalidResponse }
                responseBody = ["sub": mode == "wrong-account" ? "other" : "user"]
            case ("api-drive.mypikpak.com", "/drive/v1/about"):
                guard auth == "Bearer test-access" else { throw CloudError.invalidResponse }
                if mode == "expired" {
                    status = 401
                    responseBody = ["error": "unauthenticated"]
                } else {
                    responseBody = ["quota": ["usage": "7", "limit": "100"]]
                }
            case ("api-drive.mypikpak.com", "/drive/v1/share"):
                guard value("share_id") == "share", value("pass_code") == "1234" else {
                    throw CloudError.invalidResponse
                }
                if value("limit") == "1" {
                    responseBody = ["share_status": "OK", "pass_code_token": "initial", "files": []]
                } else if value("page_token") == nil {
                    responseBody = ["share_status": "OK", "pass_code_token": "updated",
                                    "files": [["id": "dir", "name": "folder", "kind": "drive#folder"]],
                                    "next_page_token": "next"]
                } else {
                    responseBody = ["share_status": "OK", "pass_code_token": "updated",
                                    "files": [["id": "rootfile", "name": "file", "kind": "drive#file"]]]
                }
            case ("api-drive.mypikpak.com", "/drive/v1/share/detail"):
                guard auth == "Bearer test-access", value("parent_id") == "dir",
                      ["initial", "updated"].contains(value("pass_code_token") ?? "") else {
                    throw CloudError.invalidResponse
                }
                responseBody = ["share_status": "OK", "files": [
                    ["id": "source", "name": "source.txt", "kind": "drive#file", "size": "7"]
                ]]
            case ("api-drive.mypikpak.com", "/drive/v1/files") where request.httpMethod == "GET":
                guard auth == "Bearer test-access" else { throw CloudError.invalidResponse }
                if value("parent_id") == "" {
                    var files = [["id": "own", "name": "own.txt", "kind": "drive#file", "size": "7"]]
                    if !folderName.isEmpty {
                        files.append(["id": "temp", "name": mode == "fallback-wrong-folder" ? "other" : folderName,
                                      "kind": "drive#folder"])
                    }
                    responseBody = ["files": files]
                } else if value("parent_id") == "temp" {
                    var files: [[String: String]] = []
                    if mode == "still-present" || mode == "preexisting" {
                        files = [["id": "copy", "name": "copy", "kind": "drive#file"]]
                    } else if mode.hasPrefix("fallback-") {
                        let delayed = mode == "fallback-delayed"
                            && Self.nextCount(request.value(forHTTPHeaderField: "X-Test-ID") ?? "") == 1
                        if !delayed {
                            let name = mode == "fallback-name" ? "other.txt" : "source.txt"
                            let size = mode == "fallback-size" ? "8" : (mode == "fallback-zero" ? "0" : "7")
                            let kind = mode == "fallback-directory" ? "drive#folder" : "drive#file"
                            let id = mode == "fallback-source-id" ? "source" : "copy"
                            files = [["id": id, "name": name, "kind": kind, "size": size]]
                            if mode == "fallback-multiple" || mode == "fallback-mapping" {
                                files.append(["id": "other", "name": name, "kind": kind, "size": size])
                            }
                        }
                    }
                    responseBody = ["files": files]
                } else { throw CloudError.invalidResponse }
            case ("api-drive.mypikpak.com", "/drive/v1/files"):
                guard auth == "Bearer test-access", body?["kind"] as? String == "drive#folder" else {
                    throw CloudError.invalidResponse
                }
                responseBody = ["file": ["id": "temp"]]
            case ("api-drive.mypikpak.com", "/drive/v1/share/restore"):
                guard auth == "Bearer test-access", body?["file_ids"] as? [String] == ["source"],
                      body?["ancestor_ids"] as? [String] == ["dir"], body?["parent_id"] as? String == "temp",
                      (body?["params"] as? [String: String])?["trace_file_ids"] == "source" else {
                    throw CloudError.invalidResponse
                }
                if mode == "sync-complete" {
                    responseBody = ["share_status": "OK", "restore_status": "RESTORE_COMPLETE"]
                } else if mode == "restore-mapped" {
                    responseBody = ["share_status": "OK", "restore_task_id": "task",
                                    "params": ["trace_file_ids": #"{"source":"copy"}"#]]
                } else {
                    responseBody = ["share_status": "OK", "restore_task_id": "task"]
                }
            case ("api-drive.mypikpak.com", "/drive/v1/tasks/task"):
                var params: [String: Any] = [:]
                if !mode.hasPrefix("fallback-") || mode == "fallback-mapping" {
                    params["trace_file_ids"] = mode == "wrong-mapping" ? #"{"other":"copy"}"# : #"{"source":"copy"}"#
                } else if mode == "fallback-malformed" {
                    params["trace_file_ids"] = ["source": "copy"]
                } else if mode == "fallback-conflicting" {
                    params["trace_file_ids"] = #"{"source":"other"}"#
                } else if mode == "fallback-empty-map" {
                    params["trace_file_ids"] = "{}"
                } else if mode == "fallback-empty-string" {
                    params["trace_file_ids"] = ""
                }
                if mode == "task-error-detail" || mode == "fallback-error-detail" {
                    params["error_detail"] = "partial failure"
                }
                let phase = mode == "fallback-failed" ? "PHASE_TYPE_ERROR"
                    : (mode == "fallback-pending" ? "PHASE_TYPE_RUNNING" : "PHASE_TYPE_COMPLETE")
                responseBody = ["phase": phase,
                                "params": params]
            case ("api-drive.mypikpak.com", "/drive/v1/files/copy"):
                guard auth == "Bearer test-access" else { throw CloudError.invalidResponse }
                responseBody = ["id": "copy", "kind": "drive#file", "trashed": false,
                                "parent_id": ["wrong-parent", "fallback-wrong-parent"].contains(mode) ? "other" : "temp",
                                "name": mode == "fallback-detail-mismatch" ? "other.txt" : "source.txt",
                                "size": mode == "fallback-zero" ? "0" : "7",
                                "links": ["application/octet-stream": ["url": "https://download.example.test/file"]]]
            case ("api-drive.mypikpak.com", "/drive/v1/files/other"):
                guard auth == "Bearer test-access" else { throw CloudError.invalidResponse }
                responseBody = ["id": "other", "kind": "drive#file", "trashed": false, "parent_id": "temp"]
            case ("api-drive.mypikpak.com", "/drive/v1/files/own"):
                guard auth == "Bearer test-access" else { throw CloudError.invalidResponse }
                responseBody = ["id": "own", "web_content_link": "https://download.example.test/file"]
            case ("api-drive.mypikpak.com", "/drive/v1/files:batchTrash"):
                guard auth == "Bearer test-access", body?["ids"] as? [String] == ["copy"],
                      mode != "wrong-parent" else { throw CloudError.invalidResponse }
                responseBody = [:]
            default:
                throw CloudError.invalidResponse
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: responseBody))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite
struct PikPakProviderTests {
    private func configuration(_ mode: String = "", folderName: String = "") -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PikPakMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode, "X-Test-Folder": folderName,
                                               "X-Test-ID": UUID().uuidString]
        return configuration
    }

    private func account() -> CloudAccount {
        CloudAccount(id: "pikpak:test", name: "test", cookies: [], provider: .pikpak,
                     pikPakCredential: PikPakCredential(userID: "user", accessToken: "test-access",
                                                        deviceID: "device", captchaToken: "captcha"))
    }

    private func share() throws -> CloudShareReference {
        try CloudShareReference(input: "https://mypikpak.com/s/share?pass_code=1234", passcode: "")
    }

    @Test
    func parsesLinksAndPasscodes() throws {
        let share = try share()
        #expect(share.cloud == .pikpak && share.id == "share" && share.passcode == "1234")
        #expect(try CloudShareReference(input: share.url, passcode: "abcd").passcode == "abcd")
        for input in ["https://mypikpak.com.evil.test/s/share", "http://mypikpak.com/s/share",
                      "https://mypikpak.com/s/share?pass_code=1&pass_code=2"] {
            #expect(throws: (any Error).self) { try CloudShareReference(input: input, passcode: "") }
        }
        #expect(try JSONDecoder().decode(CloudAccount.self, from: Data(#"{"id":"old","name":"old","cookies":[]}"#.utf8))
            .pikPakCredential == nil)
    }

    @Test
    func accountIdentityDriveAndExpiration() async throws {
        let service = try PikPakDriveService(account: account(), configuration: configuration())
        try await service.verify()
        #expect(try await service.capacity().used == 7)
        #expect(try await service.listDrive(directory: "0").map(\.id) == ["own"])
        #expect(try await service.storedLink(fileID: "own").host == "download.example.test")
        let wrong = try PikPakDriveService(account: account(), configuration: configuration("wrong-account"))
        await #expect(throws: (any Error).self) { try await wrong.verify() }
        let expired = try PikPakDriveService(account: account(), configuration: configuration("expired"))
        await #expect(throws: CloudError.self) { try await expired.capacity() }
    }

    @Test
    func browsesSharesWithBoundNestedPaths() async throws {
        let service = try PikPakDriveService(account: account(), configuration: configuration())
        let share = try share()
        let token = try await service.token(for: share)
        let root = try await service.list(share: share, token: token, directory: "0")
        #expect(root.map(\.id) == ["dir", "rootfile"])
        let child = try await service.list(share: share, token: token, directory: "dir")
        #expect(child.map(\.id) == ["dir/source"])
        let source = try await service.source(share: share, directory: "dir", fileID: "dir/source")
        #expect(source.shareToken == "initial")
        #expect(source.fileName == "source.txt" && source.fileSize == 7)
        let guest = PikPakDriveService(guest: configuration())
        #expect(try await guest.list(share: share, token: guest.token(for: share), directory: "0").count == 2)
        await #expect(throws: (any Error).self) {
            try await guest.list(share: share, token: token, directory: "dir")
        }
    }

    @Test
    func transferMappingAndCleanupAreAccountBound() async throws {
        let source = CloudShareSource(shareID: "share", fileID: "dir/source", shareToken: "token",
                                      fileToken: "1234", directoryID: "dir")
        let service = try PikPakDriveService(account: account(), configuration: configuration())
        let directory = try await service.createTemporaryDirectory(name: "Kiki-\(UUID().uuidString)")
        let task = try await service.beginTransfer(source: source, directoryID: directory)
        #expect(try await service.transferResult(taskID: task) == "copy")
        #expect(try await service.storedLink(fileID: "copy").host == "download.example.test")
        try await service.deleteCopy(fileID: "copy", sourceID: source.fileID, directoryID: directory)
        await #expect(throws: (any Error).self) {
            try await service.deleteCopy(fileID: "source", sourceID: source.fileID, directoryID: directory)
        }
        for mode in ["wrong-mapping", "wrong-parent", "task-error-detail"] {
            let bad = try PikPakDriveService(account: account(), configuration: configuration(mode))
            await #expect(throws: (any Error).self) { try await bad.transferResult(taskID: task) }
        }
        let stillPresent = try PikPakDriveService(account: account(), configuration: configuration("still-present"))
        await #expect(throws: (any Error).self) {
            try await stillPresent.deleteCopy(fileID: "copy", sourceID: source.fileID, directoryID: directory)
        }
    }

    @Test
    func transferFallsBackOnlyAfterCompletionAndDirectoryChecks() async throws {
        let name = "Kiki-\(UUID().uuidString)"
        let source = CloudShareSource(shareID: "share", fileID: "dir/source", shareToken: "token",
                                      fileToken: "1234", directoryID: "dir", fileName: "source.txt", fileSize: 7)
        let service = try PikPakDriveService(account: account(), configuration: configuration(folderName: name))
        let task = try await service.beginTransfer(source: source, directoryID: "temp", directoryName: name)
        for mode in ["fallback-match", "fallback-delayed", "fallback-mapping", "fallback-empty-map",
                     "fallback-empty-string"] {
            let resumed = try PikPakDriveService(account: account(), configuration: configuration(mode, folderName: name))
            #expect(try await resumed.transferResult(taskID: task) == "copy")
        }
        for mode in ["fallback-multiple", "fallback-name", "fallback-size", "fallback-directory",
                     "fallback-source-id", "fallback-wrong-parent", "fallback-detail-mismatch",
                     "fallback-malformed", "fallback-error-detail", "fallback-failed", "fallback-wrong-folder"] {
            let bad = try PikPakDriveService(account: account(), configuration: configuration(mode, folderName: name))
            await #expect(throws: (any Error).self) { try await bad.transferResult(taskID: task) }
        }
        let preexisting = try PikPakDriveService(account: account(),
                                                 configuration: configuration("preexisting", folderName: name))
        await #expect(throws: (any Error).self) {
            try await preexisting.beginTransfer(source: source, directoryID: "temp", directoryName: name)
        }
        let wrongFolder = try PikPakDriveService(account: account(),
                                                 configuration: configuration("fallback-wrong-folder", folderName: name))
        await #expect(throws: (any Error).self) {
            try await wrongFolder.beginTransfer(source: source, directoryID: "temp", directoryName: name)
        }

        let mapped = try PikPakDriveService(account: account(),
                                            configuration: configuration("restore-mapped", folderName: name))
        let mappedTask = try await mapped.beginTransfer(source: source, directoryID: "temp", directoryName: name)
        let conflicting = try PikPakDriveService(account: account(),
                                                 configuration: configuration("fallback-conflicting", folderName: name))
        await #expect(throws: (any Error).self) { try await conflicting.transferResult(taskID: mappedTask) }

        let pending = try PikPakDriveService(account: account(),
                                             configuration: configuration("fallback-pending", folderName: name))
        let poll = Task { try await pending.transferResult(taskID: task) }
        try await Task.sleep(nanoseconds: 100_000_000)
        poll.cancel()
        await #expect(throws: CancellationError.self) { try await poll.value }
    }

    @Test
    func fallbackSupportsSynchronousCompletionAndEmptyFilesButNotMissingMetadata() async throws {
        let name = "Kiki-\(UUID().uuidString)"
        let empty = CloudShareSource(shareID: "share", fileID: "dir/source", shareToken: "token",
                                     fileToken: "1234", directoryID: "dir", fileName: "source.txt", fileSize: 0)
        let service = try PikPakDriveService(account: account(),
                                             configuration: configuration("sync-complete", folderName: name))
        let task = try await service.beginTransfer(source: empty, directoryID: "temp", directoryName: name)
        let resumed = try PikPakDriveService(account: account(), configuration: configuration("fallback-zero", folderName: name))
        #expect(try await resumed.transferResult(taskID: task) == "copy")

        let unknown = CloudShareSource(shareID: "share", fileID: "dir/source", shareToken: "token",
                                       fileToken: "1234", directoryID: "dir", fileName: "source.txt")
        let unknownTask = try await service.beginTransfer(source: unknown, directoryID: "temp", directoryName: name)
        await #expect(throws: (any Error).self) { try await resumed.transferResult(taskID: unknownTask) }

        let oldMapped = #"{"source":"source","directory":"temp","copied":"copy"}"#
        #expect(try await resumed.transferResult(taskID: oldMapped) == "copy")
        let oldPending = #"{"task":"task","source":"source","directory":"temp"}"#
        let oldMapping = try PikPakDriveService(account: account(), configuration: configuration())
        #expect(try await oldMapping.transferResult(taskID: oldPending) == "copy")
        let oldWithoutMetadata = #"{"task":"task","source":"source","directory":"temp"}"#
        await #expect(throws: (any Error).self) { try await resumed.transferResult(taskID: oldWithoutMetadata) }
    }

    @Test @MainActor
    func webLoginRejectsDifferentAccount() async throws {
        let model = CloudWebLoginModel(provider: .pikpak)
        defer { model.close() }
        model.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://mypikpak.com/")!)
        for _ in 0..<100 {
            if model.pageLoaded { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(model.pageLoaded)
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('current_sub', 'user');
            localStorage.setItem('deviceid', 'prefix.device');
            localStorage.setItem('credentials_YUMx5nI8ZU8Ap8pm@user',
              JSON.stringify({sub:'other', access_token:'token'}));
            """)
        await #expect(throws: (any Error).self) { try await model.readPikPakCredential() }
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('credentials_YUMx5nI8ZU8Ap8pm@user',
              JSON.stringify({sub:'user', access_token:'token'}));
            localStorage.setItem('captcha_YUMx5nI8ZU8Ap8pm', JSON.stringify({token:'captcha'}));
            """)
        let credential = try await model.readPikPakCredential()
        #expect(credential.userID == "user")
        #expect(credential.deviceID == "device")
        #expect(credential.captchaToken == "captcha")
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.removeItem('deviceid');
            localStorage.setItem('credentials_YUMx5nI8ZU8Ap8pm@user',
              JSON.stringify({credentials:{sub:'user', access_token:'token', device_id:'bound-device'}}));
            """)
        #expect(try await model.readPikPakCredential().deviceID == "bound-device")
    }
}
