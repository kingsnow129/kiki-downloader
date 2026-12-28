import WebKit

@MainActor
final class BaiduShareClient: CloudShareService {
    private let sessionID: UUID?
    private var paths = [CloudShareDirectory.root.id: [String]()]
    private var guestStore: WKWebsiteDataStore?

    nonisolated init(sessionID: UUID?) {
        self.sessionID = sessionID
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .baidu else { throw CloudError.invalidResponse }
        return share.id
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard share.id == token, let path = paths[directory] else {
            throw CloudError.requestFailed("百度分享目录已变更，请重新解析。")
        }
        let page = try share.baiduPageURL()
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { throw CloudError.invalidResponse }
        let folder = "/" + path.joined(separator: "/")
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard let encoded = folder.addingPercentEncoding(withAllowedCharacters: safe) else { throw CloudError.invalidResponse }
        parts.percentEncodedFragment = "list/path=\(encoded)&vmode=list"
        guard let url = parts.url else { throw CloudError.invalidResponse }

        let browser = CloudWebLoginModel(provider: .baidu, webSessionID: sessionID, guestStore: guestStore,
                                         isBackgroundBrowser: true)
        let view = browser.webView
        if sessionID == nil { guestStore = view.configuration.websiteDataStore }
        var result = BaiduPageDiagnostic.Result.failed
        defer {
            browser.recordBaiduRead(.share, result: result)
            browser.close()
        }
        browser.start(page: url)
        var submitted = false
        var incomplete = false
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 250_000_000)
            if let error = browser.error { throw CloudError.requestFailed(error) }
            guard browser.pageLoaded, !view.isLoading, let current = view.url else { continue }
            guard current.scheme == "https", current.host == "pan.baidu.com",
                  BaiduProvider().shareID(from: current) == share.id else {
                throw CloudError.requestFailed("百度分享需要登录或人工验证，请到账号页检查登录状态。")
            }
            let state = try await Self.snapshot(view, path: path, submit: !submitted && !share.passcode.isEmpty)
            if state["submitted"] as? Bool == true { submitted = true }
            if state["code"] as? Bool == true, share.passcode.isEmpty {
                throw CloudError.requestFailed("请填写百度分享提取码。")
            }
            if let error = state["error"] as? String { throw CloudError.requestFailed(error) }
            if state["incomplete"] as? Bool == true { incomplete = true }
            guard let rows = state["rows"] as? [[String: String]] else { continue }
            let entries = try Self.entries(rows)
            try Task.checkCancellation()
            for entry in entries where entry.isDirectory { paths[entry.id] = path + [entry.name] }
            result = .success
            return entries
        }
        throw CloudError.requestFailed(incomplete ? "百度未完整显示此目录，请稍后刷新。"
            : "未能读取百度分享，请检查提取码、分享有效期和登录状态。")
    }

    static func snapshot(_ view: WKWebView, path: [String], submit: Bool) async throws -> [String: Any] {
        let result: Any? = try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(readPage, arguments: ["submit": submit, "path": path],
                                     in: nil, in: .defaultClient) { result in
                continuation.resume(with: result)
            }
        }
        guard let state = result as? [String: Any] else { throw CloudError.invalidResponse }
        return state
    }

    static func entries(_ rows: [[String: String]]) throws -> [CloudFileEntry] {
        var ids = Set<String>()
        return try rows.map { row in
            guard let id = row["id"], !id.isEmpty, id != "0", ids.insert(id).inserted,
                  let name = row["name"], !name.isEmpty, !name.contains("/"),
                  let label = row["size"] else { throw CloudError.invalidResponse }
            let directory = label == "-" || label.hasSuffix("个文件")
            // The page rounds KB/MB values, so only byte counts are exact.
            let bytes = label.hasSuffix("B") ? Int64(label.dropLast().trimmingCharacters(in: .whitespaces)) : nil
            return CloudFileEntry(id: id, name: name, size: directory ? nil : bytes, isDirectory: directory, token: nil)
        }
    }

    private static let readPage = #"""
    if (location.origin !== 'https://pan.baidu.com') return {};
    const text = document.body?.innerText || '';
    const input = document.querySelector('input[placeholder*="提取码"]');
    if (input && input.offsetWidth) {
        if (/提取码错误|提取码不正确/.test(text)) return {error:'百度分享提取码错误。'};
        const button = [...document.querySelectorAll('.submit-btn-text,button,a')].find(
            el => el.offsetWidth && el.innerText.trim() === '提取文件');
        if (submit && input.value && button) {
            button.click();
            return {submitted:true};
        }
        return {code:true};
    }
    const crumbs = [...document.querySelectorAll('nav[aria-label="breadcrumb"] button')];
    if (!crumbs.length) {
        if (/分享已取消|分享已失效|分享的文件已经被删除|分享的文件已过期/.test(text))
            return {error:'百度分享已失效或文件已移除。'};
        if (/请完成验证|安全验证|请输入验证码/.test(text))
            return {error:'百度需要人工验证，请在账号页检查登录状态。'};
        return {};
    }
    if (crumbs.length !== path.length + 1 || !path.every((name,i) => crumbs[i+1].innerText.trim() === name))
        return {};
    const count = [...document.querySelectorAll('.share-header-sub-item')]
        .map(el => el.innerText.match(/共\s*(\d+)\s*个文件/)).find(Boolean);
    if (!count) return {};
    const rows = [...document.querySelectorAll('dd[data-file-key]')].map(el => {
        const link = el.querySelector('.filename');
        return {id:el.dataset.fileKey, name:link?.title || link?.innerText, size:el.querySelector('.file-size')?.innerText.trim()};
    });
    if (rows.length !== Number(count[1])) return {incomplete:true};
    if (!rows.length && !/暂无文件|空文件夹|文件夹为空/.test(text)) return {};
    return {rows};
    """#
}
