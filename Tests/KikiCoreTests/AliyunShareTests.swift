import Foundation
import Testing
@testable import KikiDownloader

private final class AliyunShareMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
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
        guard let url = request.url,
              let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            client?.urlProtocol(self, didFailWithError: CloudError.invalidResponse)
            return
        }
        let mode = request.value(forHTTPHeaderField: "X-Test-Mode")
        var status = 200
        let response: [String: Any]
        if url.host != "api.aliyundrive.com" || request.httpMethod != "POST"
            || request.value(forHTTPHeaderField: "Cookie") != nil {
            status = 400
            response = [:]
        } else if url.path == "/v2/share_link/get_share_token",
                  payload["share_id"] as? String == "abc123",
                  payload["share_pwd"] as? String == "1234" {
            response = ["share_token": "share-token"]
        } else if url.path == "/adrive/v2/file/list_by_share",
                  request.value(forHTTPHeaderField: "x-share-token") == "share-token",
                  payload["share_id"] as? String == "abc123",
                  payload["parent_file_id"] as? String == "root",
                  let marker = payload["marker"] as? String {
            if mode == "repeat" {
                response = ["items": [], "next_marker": "same"]
            } else if mode == "invalid" {
                response = ["items": [["file_id": "id", "name": "name", "type": "unexpected"]]]
            } else if marker.isEmpty {
                response = ["items": [["file_id": "folder", "name": "folder", "type": "folder"]],
                            "next_marker": "next"]
            } else {
                response = ["items": [["file_id": "file", "name": "file", "type": "file", "size": 7,
                                      "content_hash": "040F06FD774092478D450774F5BA30C5DA78ACC8",
                                      "content_hash_name": mode == "other-algorithm" ? "other" : "sha1"]],
                            "next_marker": ""]
            }
        } else {
            status = 400
            response = [:]
        }
        let data = try! JSONSerialization.data(withJSONObject: response)
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite
struct AliyunShareTests {
    private func client(mode: String = "") -> AliyunShareClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AliyunShareMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        return AliyunShareClient(configuration: configuration)
    }

    @Test
    func recognizesOnlyValidShareHosts() throws {
        #expect(AliyunShareURL.id(from: try #require(URL(string: "https://www.alipan.com/s/abc123"))) == "abc123")
        #expect(AliyunShareURL.id(from: try #require(URL(string: "https://www.aliyundrive.com/s/abc123"))) == "abc123")
        #expect(AliyunShareURL.id(from: try #require(URL(string: "https://alipan.com.example.com/s/abc123"))) == nil)
        #expect(AliyunShareURL.id(from: try #require(URL(string: "http://www.alipan.com/s/abc123"))) == nil)
        #expect(AliyunShareURL.id(from: try #require(URL(string: "https://www.alipan.com/s/abc123/extra"))) == nil)
    }

    @Test
    func retrievesTokenAndAllSharePages() async throws {
        let client = client()
        let token = try await client.token(shareID: "abc123", passcode: "1234")
        let entries = try await client.list(shareID: "abc123", token: token, directory: "0")
        #expect(entries.map(\.id) == ["folder", "file"])
        #expect(entries[0].isDirectory)
        #expect(entries[1].size == 7)
        #expect(entries[1].contentHashes == [ContentHash.parse(
            "040f06fd774092478d450774f5ba30c5da78acc8", algorithm: .sha1)].compactMap { $0 })
        let unknown = try await self.client(mode: "other-algorithm").list(
            shareID: "abc123", token: token, directory: "0")
        #expect(unknown[1].contentHashes.isEmpty)
    }

    @Test
    func guestProviderBrowsesWithoutAccount() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AliyunShareMockProtocol.self]
        let client = try CloudProviders.shareService(provider: .aliyun, account: nil, configuration: configuration)
        let share = try CloudShareReference(input: "https://www.alipan.com/s/abc123", passcode: "1234")
        let token = try await client.token(for: share)
        #expect(try await client.list(share: share, token: token, directory: "0").count == 2)
    }

    @Test(arguments: ["repeat", "invalid"])
    func rejectsInvalidPaginationOrEntry(mode: String) async throws {
        let client = client(mode: mode)
        await #expect(throws: (any Error).self) {
            try await client.list(shareID: "abc123", token: "share-token", directory: "0")
        }
    }
}
