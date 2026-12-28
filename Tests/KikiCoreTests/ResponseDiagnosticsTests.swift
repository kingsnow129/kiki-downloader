import Foundation
import Testing
@testable import KikiDownloader

private final class DiagnosticMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error_code":9}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite
@MainActor
struct ResponseDiagnosticsTests {
    @Test @MainActor
    func baiduWebDiagnosticsDistinguishLoginFromSuccessfulHTTPWithoutSavingPrivateURLs() throws {
        let login = try #require(URL(string: "https://pan.baidu.com/login?redirecturl=private-folder#secret"))
        let log = ResponseDiagnostics()
        log.record(BaiduPageDiagnostic(operation: .directory, page: BaiduPageKind(login),
                                      status: 200, result: .redirected))
        let entry = try #require(log.entries.first)
        #expect(ResponseDiagnosticFilter(query: "百度", kind: .web).matches(entry))
        #expect(ResponseDiagnosticFilter(query: "pan.baidu.com").matches(entry))
        #expect(!ResponseDiagnosticFilter(kind: .api).matches(entry))
        for redacted in [true, false] {
            let text = entry.text(redacted: redacted)
            #expect(text.contains("我的网盘") && text.contains("登录页") && text.contains("200"))
            #expect(!text.contains("private-folder") && !text.contains("secret"))
        }
        #expect(BaiduPageKind(URL(string: "https://pan.baidu.com/disk/main/#/index?path=%2F")) == .drive)
        #expect(BaiduPageKind(URL(string: "https://pan.baidu.com/new-route")) == .other)
        #expect(BaiduPageKind(URL(string: "https://passport.baidu.com/")) == .passport)
    }

    private func response() -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://example.test/download?token=private-url")!,
                        statusCode: 400, httpVersion: nil,
                        headerFields: ["Set-Cookie": "session=private-cookie"])!
    }

    @Test
    func fullAndRedactedOutput() throws {
        let request = URLRequest(url: URL(string: "https://example.test/api?token=private-request")!)
        let body = Data(#"{"error_code":9,"error":"captcha_invalid","token":"private-body","name":"private-name"}"#.utf8)
        let entry = ResponseDiagnostic(request: request, response: response(), body: body)
        let full = entry.text(redacted: false)
        #expect(full.contains("private-cookie"))
        #expect(full.contains("private-request"))
        #expect(full.contains("private-body"))
        let safe = entry.text(redacted: true)
        #expect(safe.contains("error_code：9"))
        #expect(safe.contains("error：captcha_invalid"))
        for secret in ["private-url", "private-cookie", "private-request", "private-body", "private-name"] {
            #expect(!safe.contains(secret))
        }
    }

    @Test
    func redactedSummaryShowsNestedFailuresWithoutFreeTextOrDynamicKeys() {
        let body = Data(#"""
        {"data":{"errors":[{"code":"9","error":"captcha_invalid","detail":"device not match: private-id"}],
        "files":[{"name":"private-name","url":"private-url"}],"refresh_token":"private-token",
        "private-key":{"message":"private-message"},"success":false,"quota":{"usage":123456789}}}
        """#.utf8)
        let safe = ResponseDiagnostic(request: nil, response: response(), body: body).text(redacted: true)
        #expect(safe.contains("errors：数组（共 1 项"))
        #expect(safe.contains("code：9（字符串）"))
        #expect(safe.contains("error：captcha_invalid"))
        #expect(safe.contains("已知原因：device not match"))
        #expect(safe.contains("success：false"))
        #expect(safe.contains("usage：数字"))
        #expect(!safe.contains("123456789"))
        #expect(!safe.contains("private-"))
    }

    @Test
    func xunleiErrorShowsOperationAndNestedCluesWithoutRawValues() {
        let request = URLRequest(url: URL(string: "https://api-pan.xunlei.com/drive/v1/share/restore?secret=private-query")!)
        let body = Data(#"""
        {"error":"share_restore_failed","error_code":9,"error_description":"invalid parent_id private-user 12345678",
         "details":[{"type":"type.googleapis.com/google.rpc.ErrorInfo",
                     "data":{"private-key":"device not match: private-device"}}],
         "request_id":"private-request","private-field":"private-value"}
        """#.utf8)
        let safe = ResponseDiagnostic(request: request, response: response(), body: body).text(redacted: true)
        #expect(safe.contains("接口：迅雷 · 分享转存"))
        #expect(safe.contains("error：share_restore_failed"))
        #expect(safe.contains("error_description：诊断词：invalid、parent_id"))
        #expect(safe.contains("type：诊断词：errorinfo"))
        #expect(safe.contains("匿名字段1：已知原因：device not match"))
        #expect(!safe.contains("private"))
        #expect(!safe.contains("12345678"))
        #expect(!safe.contains("https://"))
    }

    @Test
    func aliyunCleanupIdentifiesMissingCopyWithoutFileID() {
        let request = URLRequest(url: URL(string: "https://api.aliyundrive.com/v2/recyclebin/trash")!)
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
        let body = Data(#"{"code":"NotFound.FileId","message":"file_id:private-file-id not found"}"#.utf8)
        let safe = ResponseDiagnostic(request: request, response: response, body: body).text(redacted: true)
        #expect(safe.contains("阿里云盘 · 清理副本"))
        #expect(safe.contains("code：NotFound.FileId"))
        #expect(!safe.contains("private-file-id"))
    }

    @Test
    func quotaRejectionIsUsefulWithoutOpeningReviewDraft() {
        let body = Data(#"""
        {"error":"share_upgrade_to_vip_super_size","error_code":9,
         "error_description":"开通超级会员提升云盘空间至6T",
         "details":[{"type":"DRIVE_SPACE_NOT_ENOUGH","data":{"unknown":"private-value"}}],
         "error_details":[{"@type":"type.googleapis.com/google.rpc.LocalizedMessage",
                           "message":"开通超级会员提升云盘空间至6T private-name"}]}
        """#.utf8)
        let safe = ResponseDiagnostic(request: nil, response: response(), body: body).text(redacted: true)
        #expect(safe.contains("error：share_upgrade_to_vip_super_size"))
        #expect(safe.contains("type：DRIVE_SPACE_NOT_ENOUGH"))
        #expect(safe.contains("error_description：开通超级会员提升云盘空间至6T"))
        #expect(safe.contains("@type：type.googleapis.com/google.rpc.LocalizedMessage"))
        #expect(!safe.contains("private-"))
    }

    @Test
    func reviewedErrorIncludesUnknownMessagesOnlyInDraft() throws {
        let body = Data(#"""
        {"error_code":9,"error":"unrecognized_example","error_description":"示例限制 12345678",
         "details":[{"type":"ExampleType","data":{"unknown":"private-data"}}],
         "error_details":[{"@type":"ExampleInfo","message":"示例原因 https://example.test/private-link"}],
         "refresh_token":"private-token"}
        """#.utf8)
        let entry = ResponseDiagnostic(request: nil, response: response(), body: body)
        let draft = try #require(entry.errorReviewDraft)
        #expect(draft.contains("error_code：9"))
        #expect(draft.contains("error：unrecognized_example"))
        #expect(draft.contains("error_description：示例限制"))
        #expect(draft.contains("error_details[0].message：示例原因"))
        #expect(!draft.contains("private-"))
        #expect(!draft.contains("12345678"))
        #expect(!entry.text(redacted: true).contains("示例原因"))
        #expect(entry.text(redacted: false).contains("private-token"))
    }

    @Test
    func redactedErrorKeepsRecognizedChinesePhrasesOnly() {
        let body = Data(#"{"error":"secret_account_value","error_description":"用户小明的网盘空间不足，请联系 13800000000"}"#.utf8)
        let safe = ResponseDiagnostic(request: nil, response: response(), body: body).text(redacted: true)
        #expect(safe.contains("空间不足"))
        #expect(!safe.contains("小明"))
        #expect(!safe.contains("13800000000"))
        #expect(!safe.contains("secret_account_value"))
    }

    @Test
    func redactedSummaryBoundsArraysAndHidesUnparsedText() {
        let array = Data(#"[null,{"code":1},{"code":2},{"code":999}]"#.utf8)
        let safe = ResponseDiagnostic(request: nil, response: response(), body: array).text(redacted: true)
        #expect(safe.contains("共 4 项，展示 3 项"))
        #expect(safe.contains("[0]：null"))
        #expect(!safe.contains("code：999"))
        let text = Data("private-server-error".utf8)
        let hidden = ResponseDiagnostic(request: nil, response: response(), body: text).text(redacted: true)
        #expect(hidden.contains("非 JSON"))
        #expect(!hidden.contains("private-server-error"))
    }

    @Test
    func downloadBodyIsNeverRecorded() throws {
        let log = ResponseDiagnostics()
        var request = URLRequest(url: URL(string: "https://example.test/")!)
        request.setValue("bytes=42-", forHTTPHeaderField: "Range")
        request.setValue(#""private-validator""#, forHTTPHeaderField: "If-Range")
        log.record(request: request, response: response(), body: Data("private-file".utf8), download: true)
        let entry = try #require(log.entries.first)
        #expect(entry.body == nil)
        #expect(entry.text(redacted: false).contains("文件下载内容未记录"))
        #expect(!entry.text(redacted: false).contains("private-file"))
        #expect(entry.text(redacted: true).contains("请求 Range：有；If-Range：有"))
        #expect(!entry.text(redacted: true).contains("private-validator"))
    }

    @Test
    func boundsAndClearAreExplicit() throws {
        let log = ResponseDiagnostics()
        for _ in 0...ResponseDiagnostics.countLimit {
            log.record(request: nil, response: response(), body: Data())
        }
        #expect(log.entries.count == ResponseDiagnostics.countLimit)
        #expect(log.discardedCount == 1)
        let oversized = Data(count: ResponseDiagnostics.byteLimit + 1)
        log.record(request: nil, response: response(), body: oversized)
        #expect(log.entries.last?.body == nil)
        #expect(log.entries.last?.bodyNotice?.contains("未记录") == true)
        log.clear()
        #expect(log.entries.isEmpty)
        #expect(log.discardedCount == 0)
    }

    @Test
    func nonUTF8BodyCanBeRecovered() {
        let body = Data([0xff, 0x00, 0x81])
        let entry = ResponseDiagnostic(request: nil, response: response(), body: body)
        #expect(entry.text(redacted: false).contains(body.base64EncodedString()))
    }

    @Test
    func filtersByKindStatusAndSearchableRequestFields() {
        var request = URLRequest(url: URL(string: "https://api.example.test/Drive/Restore?token=private-query")!)
        request.httpMethod = "POST"
        let api = ResponseDiagnostic(request: request, response: response(), body: Data("private-body".utf8))
        let downloadResponse = HTTPURLResponse(url: request.url!, statusCode: 206,
                                               httpVersion: nil, headerFields: nil)!
        let download = ResponseDiagnostic(request: request, response: downloadResponse, body: nil,
                                          isDownload: true)
        let filter = ResponseDiagnosticFilter(query: "  RESTORE  ", kind: .api, status: .error)
        #expect(filter.matches(api))
        #expect(!filter.matches(download))
        #expect(ResponseDiagnosticFilter(query: "post").matches(api))
        #expect(ResponseDiagnosticFilter(query: "example.test").matches(api))
        #expect(ResponseDiagnosticFilter(query: "400").matches(api))
        #expect(!ResponseDiagnosticFilter(query: "private-query").matches(api))
        #expect(!ResponseDiagnosticFilter(query: "private-body").matches(api))
        #expect(ResponseDiagnosticFilter(query: " ", kind: .download, status: .success).matches(download))
        #expect(!ResponseDiagnosticFilter(kind: .download, status: .error).matches(download))
    }

    @Test
    func nonHTTPResponseOnlyMatchesUnfilteredStatus() {
        let url = URL(string: "https://example.test/")!
        let response = URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
        let entry = ResponseDiagnostic(request: URLRequest(url: url), response: response, body: nil)
        #expect(ResponseDiagnosticFilter().matches(entry))
        #expect(!ResponseDiagnosticFilter(status: .success).matches(entry))
        #expect(!ResponseDiagnosticFilter(status: .error).matches(entry))
    }

    @Test
    func actualSessionResponseIsRecorded() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiagnosticMockProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.test/\(UUID().uuidString)")!
        let (data, response) = try await session.diagnosticData(for: URLRequest(url: url))
        #expect((response as? HTTPURLResponse)?.statusCode == 400)
        let recorded = try #require(ResponseDiagnostics.shared.entries.first { $0.requestURL == url.absoluteString })
        #expect(recorded.body == data)
        #expect(recorded.text(redacted: true).contains("error_code：9"))
    }

    @Test
    func exportedFileIsPrivateAndCanReplaceAnExistingFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("response.txt")
        try Data("old".utf8).write(to: output)
        try exportResponseDiagnostic("private-response", to: output)
        #expect(try String(contentsOf: output, encoding: .utf8) == "private-response")
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["response.txt"])
    }
}
