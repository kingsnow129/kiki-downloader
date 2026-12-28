import Foundation
import Testing
@testable import KikiDownloader

private final class QuarkMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body: String
        switch url.path {
        case "/cas/ajax/getTokenForQrcodeLogin":
            body = #"{"status":2000000,"data":{"members":{"token":"test-token"}}}"#
        case "/cas/ajax/getServiceTicketByQrcodeToken":
            body = #"{"status":2000000,"data":{"members":{"service_ticket":"test-ticket"}}}"#
        case "/account/info":
            if request.value(forHTTPHeaderField: "X-Test-Reject") == "true" {
                body = #"{"success":false,"data":null}"#
            } else if request.value(forHTTPHeaderField: "X-Test-Guest") == "true" {
                body = #"{"success":true,"data":{}}"#
            } else if request.value(forHTTPHeaderField: "X-Test-NicknameOnly") == "true" {
                body = #"{"success":true,"data":{"nickname":"Test"}}"#
            } else {
                body = #"{"success":true,"data":{"id":"account-1","nickname":"Test"}}"#
            }
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite
struct QuarkLoginTests {
    @Test
    func ucWebLoginKeepsOnlyUCAccountCookies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let uc = HTTPCookie(properties: [
            .name: "__pus", .value: "test-uc", .domain: ".uc.cn", .path: "/", .secure: "TRUE"
        ])!
        let quark = HTTPCookie(properties: [
            .name: "__pus", .value: "test-quark", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!
        let account = try await CloudProvider.uc.definition.verifyWebLogin(cookies: [uc, quark], session: session)
        #expect(account.id == "uc:account-1")
        #expect(account.cloud == .uc)
        #expect(account.cookies.count == 1)
        #expect(account.cookies.first?.domain == ".uc.cn")
    }

    @Test
    func ucWebLoginRejectsUnverifiedAccount() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Guest": "true"]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cookies = ["__pus", "__uid"].map { name in
            HTTPCookie(properties: [
                .name: name, .value: "test", .domain: ".uc.cn", .path: "/", .secure: "TRUE"
            ])!
        }
        await #expect(throws: CloudError.self) {
            _ = try await CloudProvider.uc.definition.verifyWebLogin(cookies: cookies, session: session)
        }
    }

    @Test
    func ucWebLoginUsesUIDWhenVerifiedResponseHasNoID() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-NicknameOnly": "true"]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cookies = ["__pus", "__uid"].map { name in
            HTTPCookie(properties: [
                .name: name, .value: "test-id", .domain: ".uc.cn", .path: "/", .secure: "TRUE"
            ])!
        }
        let account = try await CloudProvider.uc.definition.verifyWebLogin(cookies: cookies, session: session)
        #expect(account.id == "uc:test-id")
    }

    @Test
    func qrLoginValidatesAccountAndCookie() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        let cookie = HTTPCookie(properties: [
            .name: "__pus", .value: "test-cookie", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!
        let store = try #require(configuration.httpCookieStorage)
        store.setCookie(cookie)
        defer { store.deleteCookie(cookie) }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let login = QuarkLoginClient(session: session)
        let qr = try await login.newQRCode()
        #expect(qr.token == "test-token")
        #expect(URLComponents(url: qr.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "token" })?.value == "test-token")
        let account = try await login.waitForLogin(token: qr.token) { _ in }
        #expect(account.id == "account-1")
        #expect(account.name == "Test")
        #expect(account.cookies.contains { $0.name == "__pus" })
    }

    @Test
    func qrAndWebLoginUseSameReturnedAccountID() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        let cookie = HTTPCookie(properties: [
            .name: "__pus", .value: "test-cookie", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!
        let store = try #require(configuration.httpCookieStorage)
        store.setCookie(cookie)
        defer { store.deleteCookie(cookie) }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let login = QuarkLoginClient(session: session)
        let qrAccount = try await login.waitForLogin(token: "test-token") { _ in }
        let webAccount = try await login.verifyWebLogin(cookies: [cookie])
        #expect(qrAccount.id == webAccount.id)
    }

    @Test
    func loginWithoutCredentialsFails() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let login = QuarkLoginClient(session: session)
        await #expect(throws: CloudError.self) {
            _ = try await login.waitForLogin(token: "test-token") { _ in }
        }
    }

    @Test
    func webLoginValidatesAccountAndKeepsOnlyQuarkCookies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let login = QuarkLoginClient(session: session)
        let quarkCookie = HTTPCookie(properties: [
            .name: "__pus", .value: "test-cookie", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!
        let otherCookie = HTTPCookie(properties: [
            .name: "other", .value: "private", .domain: ".example.com", .path: "/"
        ])!

        let account = try await login.verifyWebLogin(cookies: [quarkCookie, otherCookie])
        #expect(account.id == "account-1")
        #expect(account.cookies.contains { $0.name == "__pus" })
        #expect(!account.cookies.contains { $0.name == "other" })
    }

    @Test
    func webLoginRejectsMissingOrUnrelatedCredentials() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let login = QuarkLoginClient(session: session)
        let otherCookie = HTTPCookie(properties: [
            .name: "__pus", .value: "test", .domain: ".example.com", .path: "/"
        ])!
        let wrongSubdomain = HTTPCookie(properties: [
            .name: "__pus", .value: "test", .domain: "other.quark.cn", .path: "/"
        ])!

        await #expect(throws: CloudError.self) {
            _ = try await login.verifyWebLogin(cookies: [otherCookie, wrongSubdomain])
        }
    }

    @Test
    func webLoginRejectsUnverifiedAccount() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Reject": "true"]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let login = QuarkLoginClient(session: session)
        let cookie = HTTPCookie(properties: [
            .name: "__pus", .value: "test", .domain: ".quark.cn", .path: "/"
        ])!

        await #expect(throws: CloudError.self) {
            _ = try await login.verifyWebLogin(cookies: [cookie])
        }
    }

    @Test
    func webLoginRejectsGuestAccountResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QuarkMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Guest": "true"]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cookies = ["__pus", "__uid"].map { name in
            HTTPCookie(properties: [
                .name: name, .value: "test", .domain: ".quark.cn", .path: "/"
            ])!
        }

        await #expect(throws: CloudError.self) {
            _ = try await QuarkLoginClient(session: session).verifyWebLogin(cookies: cookies)
        }
    }
}
