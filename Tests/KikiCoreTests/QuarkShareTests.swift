import Foundation
import Testing
import WebKit
@testable import KikiDownloader

private final class SharedTransitMockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var calls: [String: [String]] = [:]

    static func recorded(_ key: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls[key] ?? []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let key = request.value(forHTTPHeaderField: "X-Test-Case") else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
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
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let path = url.path
        let recorded = path.hasSuffix("/file/delete")
            ? "\(path):\((payload?["filelist"] as? [String] ?? []).joined(separator: ","))" : path
        Self.lock.lock()
        Self.calls[key, default: []].append(recorded)
        Self.lock.unlock()
        let result: [String: Any]
        if path.hasSuffix("/file/info/path_list"),
           payload?["file_path"] as? [String] == ["/Kiki-Transit"],
           payload?["namespace"] as? String == "0" {
            let entry = ["file_path": "/Kiki-Transit", "fid": "shared-id"]
            if key.hasSuffix("-new") {
                result = ["code": 0, "data": []]
            } else if key.hasSuffix("-ambiguous") {
                result = ["code": 0, "data": [entry, entry]]
            } else if key.hasSuffix("-missing-data") {
                result = ["code": 0]
            } else {
                result = ["code": 0, "data": [entry]]
            }
        } else if path.hasSuffix("/file"), payload?["dir_path"] as? String == "/Kiki-Transit" {
            result = ["code": 0, "data": ["fid": "shared-id"]]
        } else if path.hasSuffix("/file/sort"), value("pdir_fid") == "0" {
            result = ["code": 0, "data": ["list": [[
                "fid": "shared-id", "file_name": key.hasSuffix("-wrong-folder") ? "other" : "Kiki-Transit",
                "dir": !key.hasSuffix("-file-folder")
            ]]], "metadata": ["_total": 1]]
        } else if path.hasSuffix("/file/sort"), value("pdir_fid") == "shared-id" {
            let entries: [[String: Any]] = key.hasSuffix("-missing-copy") ? [] : [[
                "fid": "copy-id", "file_name": "copy", "dir": key.hasSuffix("-directory-copy")
            ]]
            result = ["code": 0, "data": ["list": entries], "metadata": ["_total": entries.count]]
        } else if path.hasSuffix("/file/delete"), payload?["filelist"] as? [String] == ["copy-id"] {
            result = ["code": 0, "data": [:]]
        } else {
            result = ["code": 1, "message": "unexpected request"]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: result))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class ShareMockProtocol: URLProtocol {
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
        var statusCode = 200
        var responseHeaders: [String: String]?
        let body: [String: Any]
        let validCookie = mode == "guest"
            ? (url.path.hasSuffix("/token") ? cookie.isEmpty : cookie.contains("guest-session=ok"))
            : cookie.contains("__pus=share-test")
        if url.host != "drive-pc.quark.cn" || !validCookie
            || cookie.contains("pan-only=") || value("pr") != "ucpro" {
            body = ["code": 1, "message": "invalid cookie or query \(url.path)"]
        } else if url.path.hasSuffix("/config") {
            if cookie.contains("__puus=") {
                body = ["code": 1, "message": "old session cookie was sent"]
            } else if mode == "refresh-root" {
                responseHeaders = ["Set-Cookie": "__puus=fresh; Domain=.quark.cn; Path=/; Secure; HttpOnly"]
                body = ["code": 0]
            } else if mode == "refresh-host" {
                responseHeaders = ["Set-Cookie": "__puus=fresh; Path=/; Secure; HttpOnly"]
                body = ["code": 0]
            } else if mode == "refresh-path" {
                responseHeaders = ["Set-Cookie": "__puus=fresh; Domain=.quark.cn; Path=/other; Secure"]
                body = ["code": 0]
            } else if mode == "refresh-expired" {
                responseHeaders = ["Set-Cookie": "__puus=fresh; Domain=.quark.cn; Path=/; Expires=Wed, 01 Jan 2020 00:00:00 GMT"]
                body = ["code": 0]
            } else if mode == "refresh-503" {
                statusCode = 503
                body = ["code": 1]
            } else {
                body = ["code": 0]
            }
        } else if url.path.hasSuffix("/token") {
            let requestBody = bodyObject()
            if requestBody?["pwd_id"] as? String == "abc123", requestBody?["passcode"] as? String == "1234" {
                if mode == "guest" {
                    responseHeaders = ["Set-Cookie": "guest-session=ok; Domain=.quark.cn; Path=/; Secure"]
                }
                body = ["code": 0, "data": ["stoken": "test-token"]]
            } else {
                body = ["code": 123, "message": "提取码错误", "data": ["unrelated": true]]
            }
        } else if url.path.hasSuffix("/file/sort"), request.httpMethod == "GET",
                  value("_size") == "50", value("_fetch_total") == "1",
                  value("_fetch_sub_dirs") == "0", value("fetch_all_file") == "1" {
            if value("pdir_fid") == "child" {
                body = ["code": 0, "data": ["list": [
                    ["fid": "leaf", "file_name": "leaf.txt", "size": 7, "dir": false]
                ]], "metadata": ["_total": 1]]
            } else if value("pdir_fid") == "0", value("_page") == "1" {
                let entries: [[String: Any]] = (0..<50).map {
                    ["fid": "own\($0)", "file_name": "file\($0)", "size": 20, "dir": false]
                }
                body = ["code": 0, "data": ["list": entries], "metadata": ["_total": 51]]
            } else if value("pdir_fid") == "0", value("_page") == "2" {
                let entries: [[String: Any]] = mode == "drive-incomplete" ? [] : [
                    ["fid": "child", "file_name": "folder", "dir": true]
                ]
                body = ["code": 0, "data": ["list": entries], "metadata": ["_total": 51]]
            } else {
                body = ["code": 1, "message": "unexpected drive page"]
            }
        } else if url.path.hasSuffix("/detail"), value("stoken") == "test-token",
                  value("pwd_id") == "abc123", value("_size") == "50" {
            if value("pdir_fid") == "child" {
                body = ["code": 0, "data": ["list": []], "metadata": ["_total": 0]]
            } else if value("_page") == "1" {
                let entries: [[String: Any]] = (0..<50).map {
                    ["fid": "f\($0)", "file_name": "file\($0)", "size": 20,
                     "dir": false, "share_fid_token": "entry-token"]
                }
                body = ["code": 0, "data": ["list": entries], "metadata": ["_total": 51]]
            } else if value("_page") == "2" {
                body = ["code": 0, "data": ["list": [
                    ["fid": "child", "file_name": "folder", "dir": true]
                ]], "metadata": ["_total": 51]]
            } else {
                body = ["code": 1, "message": "unexpected page"]
            }
        } else if url.path.hasSuffix("/file/download"), let requestBody = bodyObject(),
                  let ids = requestBody["fids"] as? [String], ids.count == 1 {
            if request.value(forHTTPHeaderField: "User-Agent") !=
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch" {
                statusCode = 400
                body = ["code": 23018]
            } else if ids == ["f0"], requestBody["fids_token"] as? [String] == ["entry-token"],
               requestBody["pwd_id"] as? String == "abc123",
               requestBody["stoken"] as? String == "test-token", value("entry") == "ft" {
                body = ["code": 0, "data": ["list": [
                    ["fid": "f0", "download_url": "https://assets.example.test/direct"]
                ]]]
            } else if ids == ["copy-id"], requestBody["fids_token"] == nil {
                if value("entry") != "ft" && mode == "stored-23018" {
                    statusCode = 400
                    body = ["code": 23018, "message": "private-server-detail"]
                } else if value("entry") != "ft" && mode == "stored-frequency" {
                    statusCode = 400
                    body = ["code": 31001, "msg": "请求频繁 private-server-detail"]
                } else if value("entry") != "ft" && mode == "stored-business-frequency" {
                    body = ["code": 31001, "msg": "请求频繁 private-server-detail"]
                } else if mode == "stored-429" {
                    statusCode = 429
                    responseHeaders = ["Retry-After": "30"]
                    body = ["code": 31001]
                } else if value("entry") != "ft" && mode == "stored-capacity" {
                    statusCode = 400
                    body = ["code": 31001, "message": "空间不足 private-server-detail"]
                } else if mode == "stored-200-23018" {
                    body = ["code": 23018]
                } else if mode == "stored-400-always"
                    || (mode == "stored-400-fallback" && value("entry") != "ft")
                    || (mode == "stored-500" && value("entry") != "ft") {
                    statusCode = mode == "stored-500" ? 500 : 400
                    body = ["code": 31001, "message": "private-server-detail"]
                } else {
                    body = ["code": 0, "data": ["fid": "copy-id",
                                                   "download_url": "https://assets.example.test/copy"]]
                }
            } else {
                body = ["code": 1, "message": "invalid download request"]
            }
        } else if url.path.hasSuffix("/file"), let requestBody = bodyObject(),
                  requestBody["pdir_fid"] as? String == "0",
                  requestBody["dir_path"] as? String == "/Kiki-test" {
            body = ["code": 0, "data": ["fid": "folder-id"]]
        } else if url.path.hasSuffix("/share/sharepage/save"), let requestBody = bodyObject(),
                  requestBody["fid_list"] as? [String] == ["f0"],
                  requestBody["fid_token_list"] as? [String] == ["entry-token"],
                  requestBody["to_pdir_fid"] as? String == "folder-id",
                  requestBody["pwd_id"] as? String == "abc123",
                  requestBody["stoken"] as? String == "test-token" {
            body = mode == "save-capacity"
                ? ["code": 23017, "message": "网盘空间不足"]
                : ["code": 0, "data": ["task_id": "task-id"]]
        } else if url.path.hasSuffix("/task"), value("task_id") == "task-id" {
            body = ["code": 0, "data": ["status": 2, "save_as": ["save_as_top_fids": ["copy-id"]]]]
        } else if url.path.hasSuffix("/task"), value("task_id") == "delete-task" {
            if request.value(forHTTPHeaderField: "X-Test-Mode") == "delete-failure" {
                body = ["code": 0, "data": ["status": -1, "failed_code": 77, "message": "清理失败"]]
            } else {
                body = ["code": 0, "data": ["status": 2]]
            }
        } else if url.path.hasSuffix("/file/delete"), let requestBody = bodyObject(),
                  requestBody["filelist"] as? [String] == ["copy-id"],
                  requestBody["action_type"] as? Int == 2 {
            body = ["code": 0, "data": ["task_id": "delete-task"]]
        } else {
            body = ["code": 1, "message": "unhandled request \(url.path)"]
        }
        let data = try! JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(url: url, statusCode: statusCode,
                                       httpVersion: nil, headerFields: responseHeaders)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func shareCookie(_ name: String, _ value: String, domain: String = ".quark.cn") -> CloudCookie {
    CloudCookie(HTTPCookie(properties: [
        .name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"
    ])!)
}

private func shareClient(mode: String = "") throws -> any CloudDriveService {
    let account = CloudAccount(id: "test", name: "Test", cookies: [
        shareCookie("__pus", "share-test"),
        shareCookie("pan-only", "private", domain: "pan.quark.cn")
    ])
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ShareMockProtocol.self]
    configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
    return try CloudProviders.service(account: account, configuration: configuration)
}

@Suite
struct QuarkShareTests {
    private func sharedTransitClient(provider: CloudProvider, scenario: String) throws -> any CloudDriveService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SharedTransitMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Case": "\(provider.rawValue)-\(scenario)"]
        let domain = provider == .quark ? ".quark.cn" : ".uc.cn"
        let cookie = shareCookie("__pus", "test", domain: domain)
        let account = CloudAccount(id: provider.rawValue, name: "test", cookies: [cookie], provider: provider)
        return try CloudProviders.service(account: account, configuration: configuration)
    }

    @Test(arguments: [CloudProvider.quark, .uc], ["existing", "new"])
    func sharedTransitDirectoryIsReusedOrCreated(provider: CloudProvider, scenario: String) async throws {
        let client = try sharedTransitClient(provider: provider, scenario: scenario)
        #expect(try await client.sharedTemporaryDirectory(name: "Kiki-Transit") == "shared-id")
        let calls = SharedTransitMockProtocol.recorded("\(provider.rawValue)-\(scenario)")
        #expect(calls.filter { $0 == "/1/clouddrive/file" }.count == (scenario == "new" ? 1 : 0))
        #expect(calls.contains("/1/clouddrive/file/sort"))
    }

    @Test(arguments: [CloudProvider.quark, .uc], ["ambiguous", "missing-data", "wrong-folder", "file-folder"])
    func sharedTransitDirectoryRequiresVerifiedRootFolder(provider: CloudProvider, scenario: String) async throws {
        let client = try sharedTransitClient(provider: provider, scenario: scenario)
        await #expect(throws: (any Error).self) {
            try await client.sharedTemporaryDirectory(name: "Kiki-Transit")
        }
        let calls = SharedTransitMockProtocol.recorded("\(provider.rawValue)-\(scenario)")
        #expect(!calls.contains("/1/clouddrive/file"))
        #expect(!calls.contains { $0.contains("/file/delete") })
    }

    @Test(arguments: [CloudProvider.quark, .uc], ["present-copy", "missing-copy", "directory-copy"])
    func sharedTransitCleanupDeletesOnlyConfirmedCopy(provider: CloudProvider, scenario: String) async throws {
        let client = try sharedTransitClient(provider: provider, scenario: scenario)
        if scenario == "present-copy" {
            try await client.deleteCopy(fileID: "copy-id", sourceID: "source-id", directoryID: "shared-id")
        } else {
            await #expect(throws: (any Error).self) {
                try await client.deleteCopy(fileID: "copy-id", sourceID: "source-id", directoryID: "shared-id")
            }
        }
        let calls = SharedTransitMockProtocol.recorded("\(provider.rawValue)-\(scenario)")
        let deletions = calls.filter { $0.contains("/file/delete") }
        #expect(deletions == (scenario == "present-copy" ? ["/1/clouddrive/file/delete:copy-id"] : []))
    }

    @Test @MainActor
    func baiduShareTableReadsOnlyCompleteMatchingDirectory() async throws {
        let browser = CloudWebLoginModel(provider: .baidu)
        defer { browser.close() }
        let view = browser.webView
        view.loadHTMLString("""
            <nav aria-label="breadcrumb"><button>全部文件</button><button>示例</button></nav>
            <span class="share-header-sub-item">共2个文件</span>
            <dl><dd data-file-key="42"><a class="filename">资料</a><div class="file-size">9个文件</div></dd>
            <dd data-file-key="71"><a class="filename">a.txt</a><div class="file-size">32 B</div></dd></dl>
            """, baseURL: URL(string: "https://pan.baidu.com/s/1example"))
        for _ in 0..<100 where !browser.pageLoaded {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let wrong = try await BaiduShareClient.snapshot(view, path: [], submit: false)
        #expect(wrong["rows"] == nil)
        let state = try await BaiduShareClient.snapshot(view, path: ["示例"], submit: false)
        let entries = try BaiduShareClient.entries(#require(state["rows"] as? [[String: String]]))
        #expect(entries.map(\.name) == ["资料", "a.txt"])
        #expect(entries.map(\.isDirectory) == [true, false])
        #expect(entries.last?.size == 32)
        _ = try await view.evaluateJavaScript("document.querySelector('dd').remove()")
        let partial = try await BaiduShareClient.snapshot(view, path: ["示例"], submit: false)
        #expect(partial["incomplete"] as? Bool == true)
        #expect(partial["rows"] == nil)
    }

    @Test
    func baiduShareUsesCanonicalPageAndExplicitCodeFirst() throws {
        let input = "链接：https://pan.baidu.com/s/1a_b-C?pwd=a1b2&extra=ignored#list/path=%2F"
        let link = try CloudShareReference(input: input, passcode: "")
        #expect(link.cloud == .baidu)
        #expect(try link.baiduPageURL().absoluteString == "https://pan.baidu.com/s/1a_b-C?pwd=a1b2")
        let manual = try CloudShareReference(input: input, passcode: " 1234 ")
        #expect(try manual.baiduPageURL().query == "pwd=1234")
        let redirected = try CloudShareReference(input: "https://pan.baidu.com/share/init?surl=a_b-C 提取码：A0b1", passcode: "")
        #expect(redirected.id == link.id)
        #expect(redirected.passcode == "A0b1")
        let plain = try CloudShareReference(input: "https://yun.baidu.com/s/1abc", passcode: "")
        #expect(try plain.baiduPageURL().absoluteString == "https://pan.baidu.com/s/1abc")
    }

    @Test
    func rejectsInvalidBaiduShares() {
        for input in ["https://pan.baidu.com.example.org/s/1abc", "https://pan.baidu.com/s/1abc/other",
                      "https://pan.baidu.com/s/1abc?pwd=1234&pwd=5678", "https://pan.baidu.com/share/init?surl=ab%2Fcd",
                      "https://pan.baidu.com/s/1abc?pwd=toolong"] {
            #expect(throws: (any Error).self) { try CloudShareReference(input: input, passcode: "") }
        }
    }

    @Test
    func guestBrowsesWithoutAccountAndCannotAccessOwnDrive() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ShareMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "guest"]
        configuration.httpCookieStorage?.setCookie(try #require(HTTPCookie(properties: [
            .name: "__pus", .value: "should-not-leak", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])))
        let client = try CloudProviders.shareService(provider: .quark, account: nil, configuration: configuration)
        let share = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "1234")
        let token = try await client.token(for: share)
        #expect(try await client.list(share: share, token: token, directory: "0").count == 51)
        #expect(try await client.list(share: share, token: token, directory: "child").isEmpty)
        let guest = try #require(client as? CommonCloudDriveService)
        do {
            _ = try await guest.listDrive(directory: "0")
            Issue.record("访客不应访问我的网盘")
        } catch {
            #expect(error.localizedDescription.contains("访客会话仅可读取分享"))
        }
    }

    @Test
    func readsOwnDrivePagesAndSubdirectories() async throws {
        let client = try shareClient()
        let root = try await client.listDrive(directory: "0")
        #expect(root.count == 51)
        #expect(root.last?.id == "child")
        let files = try await collectShareFiles([try #require(root.last)], directoryID: "0") {
            try await client.listDrive(directory: $0)
        }
        #expect(files.map(\.entry.id) == ["leaf"])
        #expect(files[0].subdirectories == ["folder"])
    }

    @Test
    func rejectsIncompleteOwnDriveListing() async throws {
        let client = try shareClient(mode: "drive-incomplete")
        await #expect(throws: (any Error).self) { try await client.listDrive(directory: "0") }
    }

    @Test
    func selectAllTogglesOnlyVisibleEntries() {
        let visible: Set<String> = ["one", "two"]
        #expect(toggleVisibleShareSelection(["hidden", "one"], visible: visible) == ["hidden", "one", "two"])
        #expect(toggleVisibleShareSelection(["hidden", "one", "two"], visible: visible) == ["hidden"])
        #expect(toggleVisibleShareSelection(["hidden"], visible: []) == ["hidden"])
    }

    @Test
    func searchFiltersOnlyCurrentEntriesAndDownloadAllIgnoresFilter() throws {
        let decoder = JSONDecoder()
        let entries = try decoder.decode([CloudFileEntry].self, from: Data(
            #"[{"fid":"file","file_name":"Report.txt","dir":false},{"fid":"folder","file_name":"Folder","dir":true}]"#.utf8
        ))
        let filtered = filterShareEntries(entries, query: " report ")
        #expect(filtered.map(\.id) == ["file"])
        #expect(filterShareEntries(entries, query: "folder").map(\.id) == ["folder"])
        #expect(filterShareEntries(entries, query: "  ").count == 2)
        #expect(shareEntriesForDownload(entries, selection: Set(filtered.map(\.id))).map(\.id) == ["file"])
        #expect(shareEntriesForDownload(entries, selection: nil).map(\.id) == ["file", "folder"])
    }

    @Test
    func collectsSelectedFoldersWithParentIDsAndPaths() async throws {
        let decoder = JSONDecoder()
        func entry(_ json: String) throws -> CloudFileEntry {
            try decoder.decode(CloudFileEntry.self, from: Data(json.utf8))
        }
        let file = try entry(#"{"fid":"file","file_name":"file.txt","dir":false}"#)
        let folder = try entry(#"{"fid":"folder","file_name":"Folder","dir":true}"#)
        let nested = try entry(#"{"fid":"nested","file_name":"Nested","dir":true}"#)
        let leaf = try entry(#"{"fid":"leaf","file_name":"leaf.txt","dir":false}"#)
        let files = try await collectShareFiles([file, folder], directoryID: "root") { id in
            switch id {
            case "folder": return [nested]
            case "nested": return [leaf]
            default: throw CloudError.invalidResponse
            }
        }
        #expect(files.map(\.entry.id) == ["file", "leaf"])
        #expect(files.map(\.directoryID) == ["root", "nested"])
        #expect(files[1].subdirectories == ["Folder", "Nested"])
    }

    @Test
    func rejectsCyclicShareDirectories() async throws {
        let folder = try JSONDecoder().decode(CloudFileEntry.self, from: Data(
            #"{"fid":"folder","file_name":"Folder","dir":true}"#.utf8
        ))
        do {
            _ = try await collectShareFiles([folder], directoryID: "root") { _ in [folder] }
            Issue.record("Expected a cycle to fail")
        } catch {
            #expect(error.localizedDescription.contains("重复"))
        }
    }

    @Test
    func parsesOnlyQuarkShareLinks() throws {
        let share = try CloudShareReference(input: "分享：https://pan.quark.cn/s/abc123?x=1", passcode: " 1234 ")
        #expect(share.id == "abc123")
        #expect(share.passcode == "1234")
        for input in ["https://pan.quark.cn.example.com/s/abc123",
                      "http://pan.quark.cn/s/abc123",
                      "https://pan.quark.cn/other/abc123"] {
            #expect(throws: CloudError.self) {
                _ = try CloudShareReference(input: input, passcode: "")
            }
        }
    }

    @Test
    func shareLinkPasscodesAutofillOnBulkInsertionWithoutOverridingManualInput() throws {
        let cases = [
            ("https://pan.quark.cn/s/abc123?pwd=a1b2", "a1b2"),
            ("分享 https://drive.uc.cn/s/abc123 提取码：b2c3", "b2c3"),
            ("https://www.alipan.com/s/abc123 提取码: c3d4", "c3d4"),
            ("https://pan.xunlei.com/s/abc?pwd=d4e5", "d4e5"),
            ("https://pan.baidu.com/s/1abc?pwd=e5f6", "e5f6"),
            ("https://yun.139.com/w/i/abc123 提取码：f6g7", "f6g7"),
            ("https://mypikpak.com/s/share?pass_code=g7h8", "g7h8"),
            ("https://cloud.189.cn/t/share?accessCode=h8i9", "h8i9"),
            ("https://115.com/s/share?password=i9j0", "i9j0")
        ]
        for (input, expected) in cases {
            #expect(try CloudShareReference(input: input, passcode: "").passcode == expected)
            #expect(try CloudShareReference(input: input, passcode: "m123").passcode == "m123")
            #expect(autofilledSharePasscode(previous: "", input: input, currentPasscode: "") == expected)
            #expect(autofilledSharePasscode(previous: "", input: input, currentPasscode: "manual") == nil)
        }
        #expect(autofilledSharePasscode(previous: "old text", input: cases[0].0,
                                       currentPasscode: " ") == "a1b2")
        #expect(autofilledSharePasscode(previous: "https://pan.quark.cn/s/abc123?pwd=a",
            input: "https://pan.quark.cn/s/abc123?pwd=ab", currentPasscode: "") == nil)
        #expect(autofilledSharePasscode(previous: "", input: "https://example.com/s/abc?pwd=a1b2",
                                       currentPasscode: "") == nil)
        #expect(autofilledSharePasscode(previous: "", input: "https://pan.quark.cn/s/abc123?pwd=a&pwd=b",
                                       currentPasscode: "") == nil)
    }

    @Test
    func readsEveryPageAndNavigatesDirectories() async throws {
        let client = try shareClient()
        let share = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "1234")
        let token = try await client.token(for: share)
        let entries = try await client.list(share: share, token: token, directory: "0")
        #expect(entries.count == 51)
        #expect(entries.last?.id == "child")
        #expect(entries.last?.isDirectory == true)
        let child = try await client.list(share: share, token: token, directory: "child")
        #expect(child.isEmpty)
    }

    @Test
    func displaysShareErrors() async throws {
        let client = try shareClient()
        let share = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "wrong")
        do {
            _ = try await client.token(for: share)
            Issue.record("Expected an error")
        } catch {
            #expect(error.localizedDescription.contains("提取码错误"))
        }
    }

    @Test
    func downloadAndCleanupRequestsTargetOnlyTheTransferredFile() async throws {
        let client = try shareClient()
        let share = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "1234")
        let source = try await client.source(share: share, directory: "0", fileID: "f0")
        #expect(try await client.directLink(source: source).path == "/direct")
        let directory = try await client.createTemporaryDirectory(name: "Kiki-test")
        let task = try await client.beginTransfer(source: source, directoryID: directory)
        let copy = try await client.transferResult(taskID: task)
        #expect(copy == "copy-id")
        #expect(try await client.storedLink(fileID: copy).path == "/copy")
        try await client.deleteCopy(fileID: copy)
    }

    @Test
    func storedLinkRetriesAlternateEntryAfterHTTP400() async throws {
        let client = try shareClient(mode: "stored-400-fallback")
        #expect(try await client.storedLink(fileID: "copy-id").path == "/copy")
        #expect(try await client.alternateStoredLink(fileID: "copy-id").path == "/copy")
    }

    @Test
    func refreshesSessionCookieWithoutSendingOldOne() async throws {
        let account = CloudAccount(id: "test", name: "Test", cookies: [
            shareCookie("__pus", "share-test"),
            shareCookie("__puus", "old", domain: "drive-pc.quark.cn")
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ShareMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "refresh-root"]
        let client = try CloudProviders.service(account: account, configuration: configuration)
        let downloadURL = try #require(URL(string: "https://dl-pc-zb.drive.quark.cn/file"))
        let externalURL = try #require(URL(string: "https://example.test/file"))
        let refreshed = try await client.refreshedAccount(for: downloadURL)
        let jar = try CloudCookieJar(account: refreshed, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        #expect(jar.header(for: downloadURL)?.contains("__puus=fresh") == true)
        #expect(jar.header(for: externalURL) == nil)
    }

    @Test(arguments: ["refresh-host", "refresh-path", "refresh-expired", "refresh-empty", "refresh-503"])
    func refreshFailsWhenCookieIsUnavailableOrOutsideDownloadScope(mode: String) async throws {
        let client = try shareClient(mode: mode)
        do {
            _ = try await client.refreshedAccount(for: #require(URL(string: "https://dl-pc-zb.drive.quark.cn/file")))
            Issue.record("Expected session refresh to fail")
        } catch {
            #expect(error.localizedDescription.contains(
                mode == "refresh-host" || mode == "refresh-path" ? "不适用" : mode == "refresh-503" ? "503" : "未返回"
            ))
        }
    }

    @Test(arguments: ["stored-400-always", "stored-500"])
    func storedLinkReportsHTTPAndBusinessCodesWithoutResponseDetails(mode: String) async throws {
        let client = try shareClient(mode: mode)
        do {
            _ = try await client.storedLink(fileID: "copy-id")
            Issue.record("Expected an HTTP error")
        } catch {
            #expect(error.localizedDescription.contains(mode == "stored-500" ? "HTTP 500" : "HTTP 400"))
            #expect(error.localizedDescription.contains("31001"))
            #expect(!error.localizedDescription.contains("private-server-detail"))
        }
    }

    @Test(arguments: ["stored-23018", "stored-200-23018"])
    func storedLinkDoesNotAssume23018MeansCapacity(mode: String) async throws {
        let client = try shareClient(mode: mode)
        do {
            _ = try await client.storedLink(fileID: "copy-id")
            Issue.record("Expected a 23018 error")
        } catch {
            #expect(error.localizedDescription.contains("23018"))
            #expect(!error.localizedDescription.contains("空间不足"))
            #expect(!error.localizedDescription.contains("private-server-detail"))
        }
    }

    @Test(arguments: ["stored-frequency", "stored-capacity"])
    func storedLinkShowsOnlySafeHTTPHintsAndDoesNotRetry(mode: String) async throws {
        let client = try shareClient(mode: mode)
        do {
            _ = try await client.storedLink(fileID: "copy-id")
            Issue.record("Expected an HTTP error")
        } catch {
            #expect(error.localizedDescription.contains(mode == "stored-frequency" ? "请求频率" : "空间不足"))
            #expect(!error.localizedDescription.contains("private-server-detail"))
        }
    }

    @Test(arguments: ["stored-frequency", "stored-business-frequency", "stored-429"])
    func explicitQuarkFrequencyErrorsAreClassified(mode: String) async throws {
        let client = try shareClient(mode: mode)
        do {
            _ = try await client.storedLink(fileID: "copy-id")
            Issue.record("Expected rate limiting")
        } catch let error as RateLimitError {
            #expect(!error.localizedDescription.contains("private-server-detail"))
            if mode == "stored-429" {
                #expect(try #require(error.retryAfter).timeIntervalSinceNow > 28)
            }
        } catch {
            Issue.record("Expected rate-limit error, got \(error)")
        }
    }

    @Test
    func transferReportsExplicitCapacityMessage() async throws {
        let client = try shareClient(mode: "save-capacity")
        let source = CloudShareSource(shareID: "abc123", fileID: "f0",
                                      shareToken: "test-token", fileToken: "entry-token")
        do {
            _ = try await client.beginTransfer(source: source, directoryID: "folder-id")
            Issue.record("Expected a transfer error")
        } catch {
            #expect(error.localizedDescription.contains("空间不足"))
        }
    }

    @Test
    func cleanupTaskFailureIsReported() async throws {
        let client = try shareClient(mode: "delete-failure")
        do {
            try await client.deleteCopy(fileID: "copy-id")
            Issue.record("Expected a cleanup failure")
        } catch {
            #expect(error.localizedDescription.contains("清理失败"))
        }
    }
}
