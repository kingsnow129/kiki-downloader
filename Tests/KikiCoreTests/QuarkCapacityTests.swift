import Foundation
import Testing
import WebKit
@testable import KikiDownloader

private final class CapacityMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let mode = request.value(forHTTPHeaderField: "X-Test-Mode")
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let status: Int
        let body: String
        if mode == "unauthorized" {
            status = 401
            body = #"{"code":31001}"#
        } else if mode == "business-error" {
            status = 200
            body = #"{"code":50001}"#
        } else if mode == "missing-data" {
            status = 200
            body = #"{"code":0,"data":{"total_capacity":100}}"#
        } else if url.host != "drive-pc.quark.cn" ||
                    !query.contains(where: { $0.name == "pr" && $0.value == "ucpro" }) ||
                    !cookie.contains("__pus=") || cookie.contains("pan-only=") ||
                    (cookie.contains("__pus=two") && cookie.contains("one-only=")) {
            status = 400
            body = "{}"
        } else {
            status = 200
            let used = cookie.contains("__pus=two") ? 22 : 0
            body = #"{"code":0,"data":{"use_capacity":\#(used),"total_capacity":100}}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func capacityCookie(_ name: String, _ value: String, domain: String = ".quark.cn",
                            expires: Date? = nil) -> CloudCookie {
    var properties: [HTTPCookiePropertyKey: Any] = [
        .name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"
    ]
    if let expires { properties[.expires] = expires }
    return CloudCookie(HTTPCookie(properties: properties)!)
}

private func capacityClient(mode: String = "") -> CloudCapacityClient {
    CloudCapacityClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapacityMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        return configuration
    }
}

private actor DelayedCapacityClient: CloudCapacityLoading {
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<CloudCapacity, Never>?

    func capacity(for account: CloudAccount) async throws -> CloudCapacity {
        if account.id == "two" { return CloudCapacity(used: 22, total: 100) }
        return await withCheckedContinuation { continuation in
            pending = continuation
            started = true
            startWaiter?.resume()
            startWaiter = nil
        }
    }

    func waitForFirstRequest() async {
        if started { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func finishFirstRequest() {
        pending?.resume(returning: CloudCapacity(used: 1, total: 100))
        pending = nil
    }
}

@Suite
struct QuarkCapacityTests {
    @Test @MainActor
    func baiduDriveReadsProfileCapacityAndOnlyTheRequestedFolder() async throws {
        let browser = CloudWebLoginModel(provider: .baidu, isBackgroundBrowser: true)
        defer { browser.close() }
        let view = browser.webView
        let folder = "/测试 + #&"
        view.loadHTMLString("""
            <header><span class="user-name">示例用户</span></header>
            <aside>全部文件 回收站 <span class="capacity">1.5 GB / 2 TB</span></aside>
            <nav aria-label="breadcrumb">全部文件 / 测试 + #&amp;</nav>
            <div id="total">共2个文件</div>
            <table><tbody>
            <tr><td class="filename">资料</td><td class="file-size">-</td></tr>
            <tr><td class="filename">笔记.txt</td><td class="file-size">3 KB</td></tr>
            </tbody></table>
            """, baseURL: try BaiduDriveClient.pageURL(path: folder))
        for _ in 0..<100 where !browser.pageLoaded {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let info = try await BaiduDriveClient.readPage(view, directory: nil)
        #expect(info?.capacity?.displayName == "示例用户")
        #expect(info?.capacity?.used == 1_610_612_736)
        #expect(info?.capacity?.total == 2_199_023_255_552)
        #expect(info?.capacity?.remaining == 2_197_412_642_816)
        #expect(info?.entries == nil)
        let wrong = try await BaiduDriveClient.readPage(view, directory: "/")
        #expect(wrong?.entries == nil)
        let page = try await BaiduDriveClient.readPage(view, directory: folder)
        let entries = try #require(page?.entries)
        #expect(entries.map(\.id) == [folder + "/资料", folder + "/笔记.txt"])
        #expect(entries.map(\.isDirectory) == [true, false])
        #expect(entries.last?.size == 3072)
        _ = try await view.evaluateJavaScript("document.querySelector('tr').remove()")
        let incomplete = try await BaiduDriveClient.readPage(view, directory: folder)
        #expect(incomplete?.entries == nil)
        _ = try await view.evaluateJavaScript("document.querySelector('tr').remove(); document.querySelector('#total').innerText = '共0个文件'")
        let empty = try await BaiduDriveClient.readPage(view, directory: folder)
        #expect(empty?.entries?.isEmpty == true)
        _ = try await view.evaluateJavaScript("document.body.innerText = '扫码登录'")
        let signedOut = try await BaiduDriveClient.readPage(view, directory: nil)
        #expect(signedOut == nil)
    }

    @Test
    func baiduListingRequiresAccountSessionAndCannotDownload() throws {
        var account = CloudAccount(id: "baidu-test", name: "示例", cookies: [], provider: .baidu)
        #expect(throws: (any Error).self) { try CloudProviders.driveListing(account: account) }
        account.baiduWebSessionID = UUID()
        #expect(try CloudProviders.driveListing(account: account) is BaiduDriveClient)
        #expect(throws: (any Error).self) { try CloudProviders.service(account: account) }
        #expect(throws: (any Error).self) { try BaiduDriveClient.pageURL(path: "/../invalid") }
    }

    @Test
    func capacityUsesSelectedAccountAndScopedCookies() async throws {
        let client = capacityClient()
        let one = CloudAccount(id: "one", name: "One", cookies: [
            capacityCookie("__pus", "one"),
            capacityCookie("one-only", "private"),
            capacityCookie("pan-only", "private", domain: "pan.quark.cn")
        ])
        let two = CloudAccount(id: "two", name: "Two", cookies: [capacityCookie("__pus", "two")])
        let first = try await client.capacity(for: one)
        let second = try await client.capacity(for: two)
        #expect(first.used == 0)
        #expect(first.total == 100)
        #expect(second.used == 22)
    }

    @Test(arguments: ["unauthorized", "business-error", "missing-data"])
    func capacitySurfacesServerErrors(mode: String) async throws {
        let account = CloudAccount(id: "one", name: "One", cookies: [capacityCookie("__pus", "one")])
        await #expect(throws: CloudError.self) {
            _ = try await capacityClient(mode: mode).capacity(for: account)
        }
    }

    @Test
    func capacityRejectsExpiredOrUnrelatedCredentials() async throws {
        let expired = CloudAccount(id: "one", name: "One", cookies: [
            capacityCookie("__pus", "one", expires: Date(timeIntervalSinceNow: -3600))
        ])
        let unrelated = CloudAccount(id: "two", name: "Two", cookies: [
            capacityCookie("__pus", "two", domain: ".example.com")
        ])
        for account in [expired, unrelated] {
            await #expect(throws: CloudError.self) {
                _ = try await capacityClient().capacity(for: account)
            }
        }
    }

    @Test
    @MainActor
    func cancelledAccountRequestCannotReplaceCurrentCapacity() async {
        let client = DelayedCapacityClient()
        let model = CloudCapacityModel(client: client)
        let one = CloudAccount(id: "one", name: "One", cookies: [])
        let two = CloudAccount(id: "two", name: "Two", cookies: [])
        let first = Task { await model.load(account: one) }
        await client.waitForFirstRequest()
        first.cancel()
        await model.load(account: two)
        await client.finishFirstRequest()
        await first.value
        #expect(model.capacity?.used == 22)
        #expect(!model.loading)
        #expect(model.error == nil)
    }
}
