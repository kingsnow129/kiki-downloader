import Foundation
import SwiftUI
import Darwin

enum BaiduPageKind: String {
    case drive = "个人网盘"
    case login = "登录页"
    case verification = "验证页"
    case passport = "百度账号页"
    case share = "分享页"
    case other = "未识别页面"
    case pending = "尚未加载"

    init(_ url: URL?) {
        guard let url else { self = .pending; return }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let host = url.host?.lowercased()
        if host == "pan.baidu.com", ["disk/main", "disk/home"].contains(path) {
            self = .drive
        } else if host == "pan.baidu.com", path == "login" {
            self = .login
        } else if host == "wappass.baidu.com" || host == "passport.baidu.com" {
            self = .passport
        } else if host == "verify.baidu.com" || host == "wappassport.baidu.com" || host == "captcha.baidu.com" {
            self = .verification
        } else if host == "pan.baidu.com", BaiduProvider().shareID(from: url) != nil {
            self = .share
        } else {
            self = .other
        }
    }
}

struct BaiduPageDiagnostic {
    enum Operation: String {
        case capacity = "账号信息 / 容量"
        case directory = "我的网盘"
        case share = "分享目录"
    }

    enum Result: String {
        case success = "读取成功"
        case failed = "网页加载或读取失败"
        case cancelled = "读取已取消"
        case redirected = "未进入个人网盘，无法确认登录状态"
        case unconfirmed = "未识别到已登录的个人网盘界面"
        case incomplete = "已识别个人网盘，未读取到完整数据"
    }

    let operation: Operation
    let page: BaiduPageKind
    let status: Int?
    let result: Result
}

struct ResponseDiagnostic: Identifiable {
    let id = UUID()
    let date: Date
    let method: String
    let requestURL: String
    let responseURL: String
    let status: Int?
    let headers: [String: String]
    let requestedRange: Bool
    let requestedIfRange: Bool
    let isDownload: Bool
    let body: Data?
    let bodyNotice: String?
    private(set) var baiduPage: BaiduPageDiagnostic?

    init(baiduPage: BaiduPageDiagnostic) {
        date = Date()
        method = "WebKit"
        requestURL = "https://pan.baidu.com/"
        responseURL = requestURL
        status = baiduPage.status
        headers = [:]
        requestedRange = false
        requestedIfRange = false
        isDownload = false
        body = nil
        bodyNotice = nil
        self.baiduPage = baiduPage
    }

    init(request: URLRequest?, response: URLResponse, body: Data?, bodyNotice: String? = nil,
         isDownload: Bool = false) {
        date = Date()
        method = request?.httpMethod ?? "GET"
        requestURL = request?.url?.absoluteString ?? "未知"
        responseURL = response.url?.absoluteString ?? "未知"
        requestedRange = request?.value(forHTTPHeaderField: "Range") != nil
        requestedIfRange = request?.value(forHTTPHeaderField: "If-Range") != nil
        self.isDownload = isDownload
        let http = response as? HTTPURLResponse
        status = http?.statusCode
        var responseHeaders: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] {
            responseHeaders[String(describing: key)] = String(describing: value)
        }
        headers = responseHeaders
        self.body = body
        self.bodyNotice = bodyNotice
    }

    var title: String {
        if let baiduPage { return "百度网盘 · \(baiduPage.operation.rawValue)" }
        let host = URL(string: requestURL)?.host ?? "未知地址"
        return "\(method) \(host) · \(status.map(String.init) ?? "非 HTTP")"
    }

    var path: String {
        if let baiduPage { return "\(baiduPage.page.rawValue) · \(baiduPage.result.rawValue)" }
        let path = URLComponents(string: requestURL)?.path ?? ""
        return path.isEmpty ? "/" : path
    }

    func text(redacted: Bool) -> String {
        let time = ISO8601DateFormatter().string(from: date)
        if let baiduPage {
            return "时间：\(time)\n操作：\(title)（WebKit）\n主页面 HTTP：\(status.map(String.init) ?? "未收到")\n"
                + "页面：\(baiduPage.page.rawValue)\n结果：\(baiduPage.result.rawValue)\n未记录网页地址、请求头或正文。"
        }
        if redacted {
            var result = "时间：\(time)\n方法：\(method)\nHTTP：\(status.map(String.init) ?? "未知")\n"
            if !isDownload, let operation = xunleiOperation { result += "接口：迅雷 · \(operation)\n" }
            if !isDownload, URL(string: requestURL)?.host?.lowercased() == "api.aliyundrive.com",
               path == "/v2/recyclebin/trash" {
                result += "接口：阿里云盘 · 清理副本（移入回收站）\n"
            }
            result += "地址和响应头：已隐藏\n"
            if isDownload {
                let keys = Set(headers.keys.map { $0.lowercased() })
                result += "请求 Range：\(requestedRange ? "有" : "无")；If-Range：\(requestedIfRange ? "有" : "无")\n"
                result += "响应 Content-Range：\(keys.contains("content-range") ? "有" : "无")；"
                    + "ETag：\(keys.contains("etag") ? "有" : "无")；"
                    + "Last-Modified：\(keys.contains("last-modified") ? "有" : "无")\n"
            }
            if let bodyNotice { return result + "响应体：\(bodyNotice)" }
            guard let body, !body.isEmpty else { return result + "响应体：空" }
            guard let json = try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed) else {
                return result + "响应体：非 JSON 或解析失败（\(body.count) 字节，内容已隐藏）"
            }
            return result + "响应体（脱敏，\(body.count) 字节）：\n" + Self.summary(json)
        }
        let headerText = headers.sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        let bodyText: String
        if let body {
            bodyText = String(data: body, encoding: .utf8) ?? "非 UTF-8 数据（Base64）：\n\(body.base64EncodedString())"
        } else {
            bodyText = bodyNotice ?? "无响应体"
        }
        return "时间：\(time)\n请求：\(method) \(requestURL)\n响应地址：\(responseURL)\n"
            + "HTTP：\(status.map(String.init) ?? "未知")\n\n响应头：\n\(headerText)\n\n响应体：\n\(bodyText)"
    }

    var errorReviewDraft: String? {
        guard !isDownload, let status, (400...599).contains(status), let body,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        var lines: [String] = []
        func appendFields(_ source: [String: Any], keys: [String], prefix: String) {
            for key in keys {
                guard let value = source[key] as? String, !value.isEmpty else { continue }
                // This is a local review draft, not the allowlisted shareable summary.
                let text = String(value.prefix(512))
                    .replacingOccurrences(of: #"(?i)(?:https?://|www\.)\S+|\S+@\S+|(?:bearer|cookie|authorization|password|token|secret)\s*[:= ]\s*.*|[a-z0-9_+/=-]{32,}|\d{5,}"#,
                                          with: "[已遮盖]", options: .regularExpression)
                    .components(separatedBy: .controlCharacters).joined(separator: " ")
                lines.append("\(prefix)\(key)：\(text)\(value.count > 512 ? "…" : "")")
            }
        }
        let messages = ["code", "error", "error_description", "message", "reason", "detail", "msg"]
        appendFields(object, keys: messages, prefix: "")
        for key in ["details", "error_details", "errors"] {
            guard let entries = object[key] as? [Any] else { continue }
            for (index, entry) in entries.prefix(3).enumerated() {
                guard let detail = entry as? [String: Any] else { continue }
                let prefix = "\(key)[\(index)]."
                appendFields(detail, keys: messages + ["type", "@type"], prefix: prefix)
                if let data = detail["data"] as? [String: Any] {
                    appendFields(data, keys: messages, prefix: prefix + "data.")
                }
            }
        }
        guard !lines.isEmpty else { return nil }
        return text(redacted: true) + "\n\n人工检查的错误详情：\n" + lines.joined(separator: "\n")
    }

    private var xunleiOperation: String? {
        let host = URL(string: requestURL)?.host?.lowercased()
        if host == "xluser-ssl.xunlei.com", path == "/v1/auth/token" { return "登录续期" }
        guard host == "api-pan.xunlei.com" else { return nil }
        switch path {
        case "/drive/v1/about": return "账号信息 / 容量"
        case "/drive/v1/share", "/drive/v1/share/detail": return "分享目录"
        case "/drive/v1/share/restore": return "分享转存"
        case "/drive/v1/files": return method == "POST" ? "创建目录" : "网盘目录"
        case "/drive/v1/files:batchDelete": return "删除文件"
        default: return path.hasPrefix("/drive/v1/files/") ? "文件信息" : nil
        }
    }

    private static let diagnosticWords: Set<String> = [
        "access", "account", "action", "already", "argument", "auth", "authentication",
        "bad", "blocked", "busy", "captcha", "client", "code", "conflict", "content",
        "denied", "device", "disabled", "download", "drive", "empty", "error", "exceeded",
        "exists", "expired", "fail", "failed", "file", "folder", "forbidden", "found",
        "grant", "id", "info", "insufficient", "internal", "invalid", "limit", "limited",
        "login", "match", "mismatch", "missing", "no", "not", "operation", "out", "of",
        "parameter", "params", "parent", "pass", "password", "permission", "precondition",
        "quota", "rate", "refresh", "request", "requests", "required", "resource", "restore",
        "restricted", "risk", "save", "security", "server", "session", "share", "space",
        "storage", "task", "timeout", "token", "too", "many", "transfer", "unauthorized",
        "unknown", "unsupported", "user", "verification", "verify", "vip", "wrong",
        "enough", "upgrade", "to", "super", "size", "full", "capacity", "large",
        "maximum", "free", "member", "membership", "premium", "plan", "exceed", "exceeds",
        "share_id", "parent_id", "pass_code_token", "page_token", "client_id", "device_id",
        "file_ids", "pass_code", "ancestor_ids", "specify_parent_id", "errorinfo", "badrequest"
    ]

    private static func isDiagnosticWord(_ word: String) -> Bool {
        if diagnosticWords.contains(word) { return true }
        let parts = word.split(separator: "_", omittingEmptySubsequences: false)
        return (2...6).contains(parts.count) && parts.allSatisfy { diagnosticWords.contains(String($0)) }
    }

    private static func diagnosticTerms(_ text: String) -> String {
        // Reconstruct only recognized vocabulary, never copy an arbitrary server message.
        let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        var terms: [String] = []
        for word in words where terms.count < 12 {
            if isDiagnosticWord(String(word)) { terms.append(String(word)) }
        }
        for phrase in ["空间不足", "容量不足", "已过期", "已失效", "无效", "不存在", "已取消",
                       "已删除", "参数错误", "权限不足", "禁止转存", "转存失败", "操作频繁",
                       "请求频繁", "安全验证", "验证码", "登录失效", "需要登录", "达到上限",
                       "超级会员", "提升云盘空间", "空间已满", "超出容量", "文件过大"]
            where text.contains(phrase) {
            terms.append(phrase)
        }
        return terms.joined(separator: "、")
    }

    private static func summary(_ json: Any) -> String {
        // Only emit known keys: a server may use filenames or account IDs as JSON keys.
        let codes = ["error", "error_code", "code", "errno", "status", "state", "phase"]
        let messages = ["error_description", "message", "detail", "msg", "reason", "errmsg",
                        "description", "error_message", "error_msg", "cause", "field", "parameter", "hint"]
        let fields = codes + messages + [
            "success", "ok", "errors", "details", "data", "result", "response", "meta", "metadata",
            "error_details", "error_type", "@type", "violations", "field_violations", "request_id", "trace_id",
            "quota", "usage", "limit", "use_capacity", "total_capacity", "total", "count",
            "files", "items", "list", "file", "task", "tasks", "kind", "type", "size",
            "name", "id", "file_id", "task_id", "fid", "links", "url", "web_content_link",
            "next_page_token", "expires_in", "expires_at", "access_token", "refresh_token", "captcha_token"
        ]
        let known: Set<String> = [
            "invalid_argument", "not_found", "access_denied", "failed_precondition",
            "permission_denied", "unauthenticated", "resource_exhausted", "unavailable",
            "captcha_required", "captcha_invalid", "captcha_expired", "invalid_grant",
            "invalid_token", "token_expired", "success", "failed", "pending", "running", "completed"
        ]
        let reasons = ["client_id not match", "device not match", "no client info found",
                       "captcha_invalid", "captcha_required", "captcha_expired", "invalid_grant",
                       "invalid_token", "token_expired", "too many requests"]
        var lines: [String] = []
        func visit(_ value: Any, key: String, depth: Int, inDetails: Bool = false) {
            guard lines.count < 100 else { return }
            let prefix = String(repeating: "  ", count: depth) + key + "："
            if let object = value as? [String: Any] {
                let keys = fields.filter { object[$0] != nil }
                let hidden = object.count - keys.count
                let showUnknown = inDetails && hidden > 0 && object.count <= 20 && depth < 6
                lines.append(prefix + "对象（\(object.count) 个字段，\(hidden) 个\(showUnknown ? "匿名" : "未列出")）")
                if depth >= 6 {
                    if !keys.isEmpty { lines.append(prefix + "已省略更深层级") }
                    return
                }
                for field in keys {
                    if let child = object[field] {
                        visit(child, key: field, depth: depth + 1,
                              inDetails: inDetails || ["details", "error_details", "errors"].contains(field))
                    }
                }
                if showUnknown {
                    for (index, field) in object.keys.filter({ !keys.contains($0) }).sorted().enumerated() {
                        if let child = object[field] {
                            visit(child, key: "匿名字段\(index + 1)", depth: depth + 1, inDetails: true)
                        }
                    }
                }
            } else if let array = value as? [Any] {
                let shown = depth < 6 ? min(array.count, 3) : 0
                lines.append(prefix + "数组（共 \(array.count) 项，展示 \(shown) 项）")
                for index in 0..<shown {
                    visit(array[index], key: "[\(index)]", depth: depth + 1, inDetails: inDetails)
                }
            } else if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    lines.append(prefix + (["success", "ok"].contains(key) ? String(number.boolValue) : "布尔值"))
                } else if codes.contains(key), abs(number.doubleValue) <= 9_999_999,
                          number.doubleValue == Double(number.intValue) {
                    lines.append(prefix + String(number.intValue))
                } else {
                    lines.append(prefix + "数字")
                }
            } else if let text = value as? String {
                let normalized = String(text.prefix(1024)).lowercased()
                if key == "code", text == "NotFound.FileId" {
                    lines.append(prefix + "NotFound.FileId（找不到文件）")
                } else if messages.contains(key),
                   text.range(of: #"\A开通超级会员提升云盘空间至[1-9][0-9]{0,2}[GMT]B?\z"#,
                              options: .regularExpression) != nil {
                    lines.append(prefix + text)
                } else if inDetails, key == "@type", text == "type.googleapis.com/google.rpc.LocalizedMessage" {
                    lines.append(prefix + text)
                } else if (codes.contains(key) || key == "error_type" || (inDetails && key == "type")),
                          text.utf8.count <= 80, normalized.contains("_"),
                          isDiagnosticWord(normalized) {
                    lines.append(prefix + text)
                } else if codes.contains(key), known.contains(normalized) {
                    lines.append(prefix + normalized)
                } else if codes.contains(key), (1...7).contains(normalized.utf8.count),
                          normalized.utf8.allSatisfy({ (48...57).contains($0) }) {
                    lines.append(prefix + normalized + "（字符串）")
                } else if messages.contains(key) || ["error", "code", "error_code", "error_type", "@type"].contains(key)
                            || (inDetails && (key == "type" || key.hasPrefix("匿名字段"))) {
                    let terms = diagnosticTerms(normalized)
                    lines.append(prefix + (terms.isEmpty ? "未识别的文本（已隐藏）" : "诊断词：\(terms)"))
                } else {
                    lines.append(prefix + (text.isEmpty ? "空字符串" : "字符串（已隐藏）"))
                }
                if messages.contains(key) || inDetails || key == "error" {
                    for reason in reasons where normalized.contains(reason) {
                        lines.append(prefix + "已知原因：\(reason)")
                    }
                }
            } else {
                lines.append(prefix + "null")
            }
        }
        visit(json, key: "根", depth: 0)
        if lines.count >= 100 { lines.append("摘要达到显示上限，后续内容可能已省略。") }
        return lines.joined(separator: "\n")
    }
}

enum ResponseDiagnosticKindFilter: String, CaseIterable {
    case all = "全部类型"
    case api = "网盘 API"
    case download = "文件下载"
    case web = "网盘网页"
}

enum ResponseDiagnosticStatusFilter: String, CaseIterable {
    case all = "全部状态"
    case success = "HTTP 2xx"
    case error = "HTTP 4xx / 5xx"
}

struct ResponseDiagnosticFilter {
    var query = ""
    var kind: ResponseDiagnosticKindFilter = .all
    var status: ResponseDiagnosticStatusFilter = .all

    func matches(_ entry: ResponseDiagnostic) -> Bool {
        switch kind {
        case .all: break
        case .api: if entry.isDownload || entry.baiduPage != nil { return false }
        case .download: if !entry.isDownload { return false }
        case .web: if entry.baiduPage == nil { return false }
        }
        switch status {
        case .all: break
        case .success:
            guard let code = entry.status, (200...299).contains(code) else { return false }
        case .error:
            guard let code = entry.status, (400...599).contains(code) else { return false }
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return true }
        let host = URL(string: entry.requestURL)?.host ?? ""
        return [entry.method, host, entry.path, entry.title, entry.status.map(String.init) ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

@MainActor
final class ResponseDiagnostics: ObservableObject {
    static let shared = ResponseDiagnostics()
    static let byteLimit = 16 * 1024 * 1024
    static let countLimit = 200
    @Published private(set) var entries: [ResponseDiagnostic] = []
    @Published private(set) var discardedCount = 0
    private var bodyBytes = 0

    func record(request: URLRequest?, response: URLResponse, body: Data?, download: Bool = false) {
        let capturedBody = download || (body?.count ?? 0) > Self.byteLimit ? nil : body
        let notice = download ? "文件下载内容未记录" :
            (body != nil && capturedBody == nil ? "响应体超过 16 MiB，未记录" : nil)
        let entry = ResponseDiagnostic(request: request, response: response, body: capturedBody,
                                       bodyNotice: notice, isDownload: download)
        append(entry)
    }

    func record(_ diagnostic: BaiduPageDiagnostic) {
        append(ResponseDiagnostic(baiduPage: diagnostic))
    }

    private func append(_ entry: ResponseDiagnostic) {
        bodyBytes += entry.body?.count ?? 0
        entries.append(entry)
        while entries.count > Self.countLimit || bodyBytes > Self.byteLimit {
            bodyBytes -= entries.removeFirst().body?.count ?? 0
            discardedCount += 1
        }
    }

    func clear() {
        entries.removeAll()
        bodyBytes = 0
        discardedCount = 0
    }
}

extension URLSession {
    func diagnosticData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await data(for: request)
        await MainActor.run {
            ResponseDiagnostics.shared.record(request: request, response: response, body: data)
        }
        return (data, response)
    }
}

func exportResponseDiagnostic(_ text: String, to url: URL) throws {
    let temporary = url.deletingLastPathComponent()
        .appendingPathComponent(".kiki-response-\(UUID().uuidString).tmp")
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { _ = close(descriptor) }
    do {
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try file.write(contentsOf: Data(text.utf8))
        try file.synchronize()
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    } catch {
        if unlink(temporary.path) != 0 {
            throw CloudError.requestFailed("导出失败且无法清理临时文件 \(temporary.path)：\(error.localizedDescription)")
        }
        throw error
    }
}
