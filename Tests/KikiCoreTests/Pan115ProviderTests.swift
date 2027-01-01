import Foundation
import Security
import Testing
@testable import KikiDownloader

private final class Pan115MockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var deletionCount = 0
    static var deletions: Int {
        lock.lock()
        defer { lock.unlock() }
        return deletionCount
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url else { throw CloudError.invalidResponse }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let mode = request.value(forHTTPHeaderField: "X-Test-Mode") ?? ""
            let folder = request.value(forHTTPHeaderField: "X-Test-Folder") ?? ""
            let response: [String: Any]
            switch (url.host, url.path) {
            case ("webapi.115.com", "/user/info"):
                guard cookie.contains("UID=123_session") else { throw CloudError.invalidResponse }
                response = ["state": true, "data": "test"]
            case ("webapi.115.com", "/files/index_info"):
                guard cookie.contains("UID=123_session") else { throw CloudError.invalidResponse }
                response = ["state": true, "data": ["space_info": ["all_total": ["size": "100"],
                                                                     "all_use": ["size": "7"]]]]
            case ("115cdn.com", "/webapi/share/snap"):
                guard value("share_code") == "share", value("receive_code") == "1234" else {
                    throw CloudError.invalidResponse
                }
                response = ["state": true, "data": ["count": 1, "list": [
                    ["fid": "source", "n": "test.txt", "s": 7]
                ]]]
            case ("webapi.115.com", "/files"):
                guard cookie.contains("UID=123_session") else { throw CloudError.invalidResponse }
                let directory = value("cid") ?? ""
                let rows: [[String: Any]]
                if mode == "pagination" {
                    let offset = Int(value("offset") ?? "") ?? -1
                    rows = offset == 0 ? (0..<100).map { ["fid": "f\($0)", "n": "file\($0)", "s": 7] }
                        : [["fid": "last", "n": "last", "s": 7]]
                    response = ["state": true, "count": 101, "data": rows]
                    break
                } else if directory == "0" {
                    rows = [["cid": "temp", "n": mode == "wrong-folder" ? "other" : folder]]
                } else if directory == "temp" {
                    switch mode {
                    case "copy":
                        rows = [["fid": "copy", "n": "test.txt", "s": 7, "pc": "pickcode"]]
                    case "cleanup":
                        rows = Self.deletions == 0 ? [["fid": "copy", "n": "test.txt", "s": 7]] : []
                    case "wrong-size":
                        rows = [["fid": "copy", "n": "test.txt", "s": 8]]
                    case "multiple":
                        rows = [["fid": "copy", "n": "test.txt", "s": 7],
                                ["fid": "another", "n": "test.txt", "s": 7]]
                    default: rows = []
                    }
                } else { throw CloudError.invalidResponse }
                response = ["state": true, "count": rows.count, "data": rows]
            case ("webapi.115.com", "/share/receive"):
                guard cookie.contains("UID=123_session") else { throw CloudError.invalidResponse }
                response = ["state": true]
            case ("webapi.115.com", "/rb/delete"):
                guard cookie.contains("UID=123_session") else { throw CloudError.invalidResponse }
                var body = request.httpBody ?? Data()
                if body.isEmpty, let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let length = stream.read(&buffer, maxLength: buffer.count)
                        if length <= 0 { break }
                        body.append(contentsOf: buffer.prefix(length))
                    }
                }
                var form = URLComponents()
                form.percentEncodedQuery = String(data: body, encoding: .utf8)
                guard form.queryItems?.first(where: { $0.name == "fid[0]" })?.value == "copy" else {
                    throw CloudError.invalidResponse
                }
                Self.lock.lock()
                Self.deletionCount += 1
                Self.lock.unlock()
                response = ["state": true]
            default:
                throw CloudError.invalidResponse
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                  headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: response))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class Pan115LinkMockProtocol: URLProtocol {
    static let privateKey: SecKey = {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024]
        return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
    }()
    static var publicKey: SecKey { SecKeyCopyPublicKey(privateKey)! }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "proapi.115.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func transform(_ input: [UInt8], _ mask: [UInt8]) -> [UInt8] {
        let prefix = input.count % 4
        return input.indices.map { index in input[index] ^ mask[(index < prefix ? index : index - prefix) % mask.count] }
    }

    override func startLoading() {
        do {
            guard let url = request.url, url.host == "proapi.115.com",
                  request.value(forHTTPHeaderField: "Cookie")?.contains("UID=123_session") == true else {
                throw CloudError.invalidResponse
            }
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let length = stream.read(&buffer, maxLength: buffer.count)
                    if length <= 0 { break }
                    data.append(contentsOf: buffer.prefix(length))
                }
            }
            var form = URLComponents()
            form.percentEncodedQuery = String(data: data, encoding: .utf8)
            guard let encoded = form.queryItems?.first(where: { $0.name == "data" })?.value,
                  let encrypted = Data(base64Encoded: encoded), encrypted.count % 128 == 0 else {
                throw CloudError.invalidResponse
            }
            var clear = Data()
            for offset in stride(from: 0, to: encrypted.count, by: 128) {
                guard let part = SecKeyCreateDecryptedData(Self.privateKey, .rsaEncryptionPKCS1,
                    encrypted.subdata(in: offset..<(offset + 128)) as CFData, nil) as Data? else {
                    throw CloudError.invalidResponse
                }
                clear.append(part)
            }
            guard clear.count > 16 else { throw CloudError.invalidResponse }
            let key = Array(clear.prefix(16))
            let table: [UInt8] = [0xf0, 0xbf, 0x1a, 0x7d]
            let four = (0..<4).map { (key[$0] &+ table[$0]) ^ table[3 - $0] }
            let long: [UInt8] = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46]
            let requestBody = transform(Array(transform(Array(clear.dropFirst(16)), long).reversed()), four)
            guard let payload = try JSONSerialization.jsonObject(with: Data(requestBody)) as? [String: String] else {
                throw CloudError.invalidResponse
            }
            let responseBody: [String: Any]
            if url.path == "/app/share/downurl", payload["file_id"] == "source" {
                responseBody = ["file_id": "source", "url": ["url": "https://cdn.example.test/files/video"],
                                "sha1": "040F06FD774092478D450774F5BA30C5DA78ACC8"]
            } else if url.path == "/app/chrome/downurl", payload["pickcode"] == "pickcode" {
                responseBody = ["copy": ["url": ["url": "https://cdn.example.test/files/video"]]]
            } else {
                throw CloudError.invalidResponse
            }
            let message = try JSONSerialization.data(withJSONObject: responseBody)
            let twelve: [UInt8] = [0xac, 0x82, 0x21, 0x14, 0xc1, 0x58, 0x58, 0xc1, 0x14, 0x21, 0x82, 0xac]
            let encodedBody = transform(Array(transform(Array(message), four).reversed()), twelve)
            let signedMessage = Data(repeating: 0, count: 16) + Data(encodedBody)
            var signature = Data()
            for offset in stride(from: 0, to: signedMessage.count, by: 117) {
                let part = signedMessage.subdata(in: offset..<min(offset + 117, signedMessage.count))
                let padding = [UInt8](repeating: 0xff, count: 125 - part.count)
                let block = Data([0, 1] + padding + [0]) + part
                guard let signed = SecKeyCreateSignature(Self.privateKey, .rsaSignatureRaw,
                                                          block as CFData, nil) as Data? else {
                    throw CloudError.invalidResponse
                }
                signature.append(signed)
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Set-Cookie": "guest=temporary; Path=/files; Secure"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(
                withJSONObject: ["state": true, "data": signature.base64EncodedString()]))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct Pan115ProviderTests {
    private final class MemoryStorage: CloudAccountStorage {
        var data: Data?
        func read() throws -> Data? { data }
        func write(_ data: Data) throws { self.data = data }
    }

    private func configuration(_ mode: String = "", folder: String = "") -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Pan115MockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode, "X-Test-Folder": folder]
        return configuration
    }

    private func cookie(_ value: String = "123_session") -> HTTPCookie {
        HTTPCookie(properties: [.name: "UID", .value: value, .domain: ".115.com",
                                .path: "/", .secure: "TRUE"])!
    }

    private func account() -> CloudAccount {
        CloudAccount(id: "pan115:test", name: "test", cookies: [CloudCookie(cookie())],
                     provider: .pan115, pan115UserID: "123")
    }

    @Test
    func linksAndLegacyState() throws {
        let share = try CloudShareReference(input: "https://115.com/s/share?password=1234", passcode: "")
        #expect(share.cloud == .pan115 && share.id == "share" && share.passcode == "1234")
        #expect(try CloudShareReference(input: "https://115.com/sw12345678-abcd", passcode: "").passcode == "abcd")
        #expect(try CloudShareReference(input: "https://115.com/#/s/share?password=1234", passcode: "").passcode == "1234")
        #expect(throws: (any Error).self) {
            try CloudShareReference(input: "https://115.com.evil.test/s/share", passcode: "")
        }
        #expect(throws: (any Error).self) {
            try CloudShareReference(input: "https://115.com/s/share?password=1&password=2", passcode: "")
        }
        #expect(Pan115Provider().shareID(from: URL(string: "https://115.com/s/share#/")!) == nil)
        let old = Data(#"{"accountID":"old","fileID":"file","fileSize":7}"#.utf8)
        #expect(try JSONDecoder().decode(CloudDriveDownloadState.self, from: old).directoryID == nil)
    }

    @Test
    func loginListingAndAccountIdentity() async throws {
        let verified = try await Pan115Provider.verify(cookies: [cookie()], configuration: configuration())
        #expect(verified.pan115UserID == "123")
        let service = try Pan115DriveService(account: account(), configuration: configuration("pagination"))
        #expect(try await service.capacity().used == 7)
        #expect(try await service.listDrive(directory: "0").count == 101)
        var other = account()
        other.pan115UserID = "999"
        #expect(throws: (any Error).self) { try Pan115DriveService(account: other, configuration: configuration()) }
        await #expect(throws: (any Error).self) {
            try await Pan115Provider.verify(cookies: [cookie(), cookie("456_other")], configuration: configuration())
        }
    }

    @Test @MainActor
    func manualCookieLoginValidatesAndReusesAccount() async throws {
        let storage = MemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        try await Pan115CookieInput.add("Cookie: UID=123_session; CID=value; SEID=part=two\n",
                                        to: accounts, configuration: configuration())
        let original = try #require(accounts.accounts.first)
        #expect(original.pan115UserID == "123")
        #expect(original.cookies.first(where: { $0.name == "SEID" })?.value == "part=two")
        try await Pan115CookieInput.add("UID=123_session; CID=updated",
                                        to: accounts, configuration: configuration())
        #expect(accounts.accounts.count == 1)
        #expect(accounts.accounts.first?.id == original.id)
        #expect(CloudAccounts(storage: storage).accounts.first?.id == original.id)
        await #expect(throws: (any Error).self) {
            try await Pan115CookieInput.add("UID=456_session", to: accounts, configuration: configuration())
        }
        #expect(accounts.accounts.count == 1)
    }

    @Test
    func manualCookieRejectsAmbiguousOrMalformedInput() {
        for value in ["", "UID=123; uid=456", "UID=abc\nCookie: UID=def",
                      "UID=123; no-equals", "UID=123; broken=two words"] {
            #expect(throws: (any Error).self) { try Pan115CookieInput.parse(value) }
        }
    }

    @Test
    func transferRequiresUniqueMatchingCopy() async throws {
        let folder = "Kiki-\(UUID().uuidString)"
        let share = try CloudShareReference(input: "https://115.com/s/share?password=1234", passcode: "")
        let service = try Pan115DriveService(account: account(), configuration: configuration(folder: folder))
        let source = try await service.source(share: share, directory: "0", fileID: "source")
        let task = try await service.beginTransfer(source: source, directoryID: "temp", directoryName: folder)
        let matching = try Pan115DriveService(account: account(), configuration: configuration("copy", folder: folder))
        #expect(try await matching.transferResult(taskID: task) == "copy")
        for mode in ["wrong-size", "multiple"] {
            let invalid = try Pan115DriveService(account: account(), configuration: configuration(mode, folder: folder))
            await #expect(throws: (any Error).self) { try await invalid.transferResult(taskID: task) }
        }

        let occupied = try Pan115DriveService(account: account(), configuration: configuration("copy", folder: folder))
        await #expect(throws: (any Error).self) {
            try await occupied.beginTransfer(source: source, directoryID: "temp", directoryName: folder)
        }
        let taskID = UUID()
        let renamed = try Pan115DriveService(account: account(), configuration: configuration(
            "wrong-folder", folder: "Kiki-\(taskID.uuidString)"))
        let before = Pan115MockProtocol.deletions
        await #expect(throws: (any Error).self) {
            try await renamed.cleanupTransfer(fileID: "copy", sourceID: "source", directoryID: "temp", taskID: taskID)
        }
        #expect(Pan115MockProtocol.deletions == before)
    }

    @Test
    func encryptedShareLinkCarriesOnlyScopedDownloadCookie() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Pan115LinkMockProtocol.self, Pan115MockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "copy"]
        let service = try Pan115DriveService(account: account(), configuration: configuration,
                                             publicKey: Pan115LinkMockProtocol.publicKey)
        let share = try CloudShareReference(input: "https://115.com/s/share?password=1234", passcode: "")
        let token = try await service.token(for: share)
        let source = CloudShareSource(shareID: "share", fileID: "source", shareToken: token, fileToken: "1234")
        let link = try await service.directLink(source: source)
        let cookie = try #require(await service.downloadCookie(for: link))
        #expect(link.absoluteString == "https://cdn.example.test/files/video")
        #expect(cookie.name == "guest" && cookie.value == "temporary")
        #expect(cookie.host == "cdn.example.test" && cookie.path == "/files/video")
        #expect(await service.downloadHashes(for: link) == [ContentHash.parse(
            "040f06fd774092478d450774f5ba30c5da78acc8", algorithm: .sha1)].compactMap { $0 })
        #expect(try await service.downloadCookie(for: URL(string: "https://other.example.test/files/video")!) == nil)
        #expect(try await service.storedLink(fileID: "copy", directoryID: "temp") == link)
    }

    @Test
    func cleanupOnlyDeletesConfirmedCopyInTaskDirectory() async throws {
        let taskID = UUID()
        let folder = "Kiki-\(taskID.uuidString)"
        let service = try Pan115DriveService(account: account(), configuration: configuration("cleanup", folder: folder))
        let before = Pan115MockProtocol.deletions
        await #expect(throws: (any Error).self) {
            try await service.cleanupTransfer(fileID: "source", sourceID: "source",
                                              directoryID: "temp", taskID: taskID)
        }
        #expect(Pan115MockProtocol.deletions == before)
        let result = try await service.cleanupTransfer(fileID: "copy", sourceID: "source",
                                                       directoryID: "temp", taskID: taskID)
        if case .retained = result {} else { Issue.record("临时目录应保留") }
        #expect(Pan115MockProtocol.deletions == before + 1)
    }

    @Test
    func downloadCookieDoesNotEscapeExactURLPathOrHost() throws {
        let jar = try CloudCookieJar(account: account(), storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        let url = URL(string: "https://cdn.example.test/files/video")!
        let cookie = CloudScopedDownloadCookie(name: "guest", value: "temporary", host: "cdn.example.test",
                                               path: "/files/video")
        try jar.setDownloadCookie(cookie, for: url)
        #expect(jar.header(for: url) == "guest=temporary")
        for address in ["https://cdn.example.test/files/video/extra", "https://cdn.example.test/files/video2",
                        "https://other.example.test/files/video", "http://cdn.example.test/files/video",
                        "https://cdn.example.test:8443/files/video"] {
            #expect(jar.header(for: URL(string: address)!) == nil)
        }
        #expect(jar.header(for: URL(string: "https://webapi.115.com/")!)?.contains("UID=123_session") == true)
        #expect(!jar.savedCookies.contains { $0.name == "guest" })
        let redirect = URLRequest(url: URL(string: "https://other.example.test/files/video")!)
        #expect(shareRedirectRequest(redirect, cookies: jar)?.value(forHTTPHeaderField: "Cookie") == nil)
        let same = URLRequest(url: URL(string: "https://cdn.example.test/files/video?new=1")!)
        #expect(shareRedirectRequest(same, cookies: jar)?.value(forHTTPHeaderField: "Cookie") == "guest=temporary")
        let invalid = CloudScopedDownloadCookie(name: "guest", value: "bad; UID=leak", host: "cdn.example.test",
                                                path: "/files/video")
        #expect(throws: (any Error).self) { try jar.setDownloadCookie(invalid, for: url) }
    }

    @Test
    func wireRejectsMalformedInputs() throws {
        let publicKey = try Pan115Wire.publicKey()
        #expect(throws: (any Error).self) {
            try Pan115Wire.decode("not base64", key: Data(repeating: 0, count: 16), publicKey: publicKey)
        }
        #expect(throws: (any Error).self) {
            try Pan115Wire.encode(Data(), key: Data(), publicKey: publicKey)
        }
    }

    @Test
    func wireInteroperatesWithLocalRSAKey() throws {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024]
        let privateKey = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, &error))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let key = Data(repeating: 0, count: 16)
        let four: [UInt8] = [0x8d, 0xa5, 0xa5, 0x8d]
        let twelve: [UInt8] = [0xac, 0x82, 0x21, 0x14, 0xc1, 0x58, 0x58, 0xc1, 0x14, 0x21, 0x82, 0xac]
        let long: [UInt8] = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46]
        func transform(_ input: [UInt8], _ mask: [UInt8]) -> [UInt8] {
            let prefix = input.count % 4
            return input.indices.map { index in input[index] ^ mask[(index < prefix ? index : index - prefix) % mask.count] }
        }

        let payload = Data(#"{"pickcode":"test"}"#.utf8)
        let encoded = try Pan115Wire.encode(payload, key: key, publicKey: publicKey)
        let ciphertext = try #require(Data(base64Encoded: encoded))
        let clear = try #require(SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1,
                                                           ciphertext as CFData, &error) as Data?)
        #expect(clear.prefix(16) == key)
        let decodedRequest = transform(Array(transform(Array(clear.dropFirst(16)), long).reversed()), four)
        #expect(Data(decodedRequest) == payload)

        let expected = Data(#"{"file":{"url":"https://example.test/file"}}"#.utf8)
        let body = transform(Array(transform(Array(expected), four).reversed()), twelve)
        let message = key + Data(body)
        let padding = [UInt8](repeating: 0xff, count: 128 - message.count - 3)
        let block = Data([0, 1] + padding + [0]) + message
        let signature = try #require(SecKeyCreateSignature(privateKey, .rsaSignatureRaw, block as CFData, &error) as Data?)
        #expect(try Pan115Wire.decode(signature.base64EncodedString(), key: key, publicKey: publicKey) == expected)
    }
}
