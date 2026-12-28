import Foundation
import Testing
import WebKit
@testable import KikiDownloader

@MainActor
private final class WebLoadObserver: NSObject, WKNavigationDelegate {
    var finished = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
}

private final class AliyunLoginMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let valid = url.host == "api.aliyundrive.com" && url.path == "/v2/user/get"
            && request.httpMethod == "POST"
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token"
            && request.value(forHTTPHeaderField: "Cookie") == nil
        let mode = request.value(forHTTPHeaderField: "X-Test-Mode")
        let status = valid ? (mode == "expired" ? 401 : 200) : 400
        let payload: [String: Any]
        switch mode {
        case "missing-user": payload = ["default_drive_id": "drive"]
        case "missing-drive": payload = ["user_id": "user"]
        case "resource-only": payload = ["user_id": "user", "resource_drive_id": "resource"]
        default:
            payload = ["user_id": "user", "nick_name": "name", "default_drive_id": "drive",
                       "resource_drive_id": "resource"]
        }
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite
struct AliyunLoginTests {
    @Test @MainActor
    func isolatedWebSessionsPersistWithoutAWindow() async throws {
        guard #available(macOS 14.0, *) else { return }
        let firstID = UUID()
        let otherID = UUID()
        do {
            func load(_ id: UUID) async throws -> WKWebView {
                let config = WKWebViewConfiguration()
                config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
                let web = WKWebView(frame: .zero, configuration: config)
                let observer = WebLoadObserver()
                web.navigationDelegate = observer
                web.loadHTMLString("<html><body>test</body></html>", baseURL: URL(string: "https://kiki-test.invalid/")!)
                for _ in 0..<100 {
                    if observer.finished { return web }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                throw CloudError.requestFailed("离屏网页加载超时。")
            }
            var first: WKWebView? = try await load(firstID)
            _ = try await first?.evaluateJavaScript("localStorage.setItem('test', 'value')")
            var same: WKWebView? = try await load(firstID)
            var other: WKWebView? = try await load(otherID)
            #expect(try await same?.evaluateJavaScript("localStorage.getItem('test')") as? String == "value")
            #expect(try await other?.evaluateJavaScript("localStorage.getItem('test') === null") as? Bool == true)
            var model: CloudWebLoginModel? = CloudWebLoginModel(provider: .aliyun, webSessionID: firstID)
            model?.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://www.alipan.com/")!)
            for _ in 0..<100 {
                if model?.pageLoaded == true { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            #expect(model?.pageLoaded == true)
            _ = try await model?.webView.evaluateJavaScript("""
                sessionStorage.setItem('token', JSON.stringify({access_token: 'old'}));
                localStorage.setItem('token', JSON.stringify({access_token: 'new'}));
                """)
            #expect(try await model?.readAliyunToken(excluding: "old") == "new")
            model?.close()
            model = nil
            first?.stopLoading()
            same?.stopLoading()
            other?.stopLoading()
            first = nil
            same = nil
            other = nil
            try await Task.sleep(nanoseconds: 1_000_000_000)
        } catch {
            try await WKWebsiteDataStore.remove(forIdentifier: firstID)
            try await WKWebsiteDataStore.remove(forIdentifier: otherID)
            throw error
        }
        try await WKWebsiteDataStore.remove(forIdentifier: firstID)
        try await WKWebsiteDataStore.remove(forIdentifier: otherID)
    }

    private func client(_ mode: String = "") -> AliyunLoginClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AliyunLoginMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        return AliyunLoginClient(configuration: configuration)
    }

    @Test
    func verifiesAccountIdentity() async throws {
        let result = try await client().verify(accessToken: "test-token")
        #expect(result.userID == "user")
        #expect(result.name == "name")
        #expect(result.resourceDriveID == "resource")
    }

    @Test
    func acceptsAccountWithResourceDriveOnly() async throws {
        let result = try await client("resource-only").verify(accessToken: "test-token")
        #expect(result.defaultDriveID == "resource")
    }

    @Test(arguments: ["expired", "missing-user", "missing-drive"])
    func rejectsUnverifiedAccounts(mode: String) async {
        await #expect(throws: (any Error).self) {
            try await client(mode).verify(accessToken: "test-token")
        }
    }

    @Test(arguments: ["", "token\r\ninvalid"])
    func rejectsInvalidTokens(token: String) async {
        await #expect(throws: (any Error).self) {
            try await client().verify(accessToken: token)
        }
    }

    @Test
    func refusesCredentialBearingRedirects() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let original = try #require(URL(string: "https://api.aliyundrive.com/v2/user/get"))
        let destination = try #require(URL(string: "https://other.example.test/"))
        let response = try #require(HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil,
                                                     headerFields: ["Location": destination.absoluteString]))
        let task = session.dataTask(with: original)
        var redirected = URLRequest(url: destination)
        redirected.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
        var accepted = true
        AliyunRedirectDelegate().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                             newRequest: redirected) { accepted = $0 != nil }
        #expect(!accepted)
    }
}
