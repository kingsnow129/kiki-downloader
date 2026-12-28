import WebKit

struct BaiduDriveClient: CloudDriveListing {
    private let sessionID: UUID

    init(account: CloudAccount) throws {
        guard account.cloud == .baidu, let id = account.baiduWebSessionID else {
            throw CloudError.requestFailed("百度网盘账号缺少独立网页会话，请重新添加。")
        }
        sessionID = id
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        let path = directory == "0" ? "/" : directory
        guard let entries = try await load(directory: path).entries else { throw CloudError.invalidResponse }
        return entries
    }

    func capacity() async throws -> CloudCapacity {
        guard let capacity = try await load(directory: nil).capacity else { throw CloudError.invalidResponse }
        return capacity
    }

    static func pageURL(path: String) throws -> URL {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard path.hasPrefix("/"), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let encoded = path.addingPercentEncoding(withAllowedCharacters: safe),
              let url = URL(string: BaiduProvider.home + "#/index?category=all&path=" + encoded) else {
            throw CloudError.invalidResponse
        }
        return url
    }

    struct Page {
        let nickname: String
        var capacity: CloudCapacity?
        var entries: [CloudFileEntry]?
    }

    @MainActor
    private func load(directory: String?) async throws -> Page {
        let browser = CloudWebLoginModel(provider: .baidu, webSessionID: sessionID, isBackgroundBrowser: true)
        let view = browser.webView
        var result = BaiduPageDiagnostic.Result.failed
        defer {
            browser.recordBaiduRead(directory == nil ? .capacity : .directory, result: result)
            browser.close()
        }
        browser.start(page: try Self.pageURL(path: directory ?? "/"))
        var signedIn = false
        var landing: BaiduPageKind = .pending
        var stableSince = ContinuousClock.now
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 250_000_000)
            if let error = browser.error { throw CloudError.requestFailed(error) }
            guard browser.pageLoaded, !view.isLoading, let url = view.url else {
                stableSince = .now
                continue
            }
            let kind = BaiduPageKind(url)
            if kind != landing {
                landing = kind
                stableSince = .now
                signedIn = false
            }
            if kind != .drive {
                // 百度登录页可能在加载后再自动跳回个人网盘。
                guard stableSince.duration(to: .now) >= .seconds(4) else { continue }
                result = .redirected
                switch kind {
                case .login:
                    throw CloudError.requestFailed("百度返回了登录页，当前网页会话未被识别。请在「账号」中打开原账号网页，确认登录后刷新。")
                case .verification, .passport:
                    throw CloudError.requestFailed("百度跳转到\(kind.rawValue)，请在「账号」中打开原账号网页完成确认后刷新。")
                default:
                    throw CloudError.requestFailed("百度打开了非预期页面，无法判断登录是否过期。请检查原账号网页并查看「日志」。")
                }
            }
            guard let page = try await Self.readPage(view, directory: directory), view.url == url else { continue }
            signedIn = true
            if directory == nil ? page.capacity != nil : page.entries != nil {
                result = .success
                return page
            }
        }
        result = signedIn ? .incomplete : .unconfirmed
        if !signedIn { throw CloudError.requestFailed("无法确认百度网盘登录状态，请检查原账号网页后重试。") }
        throw CloudError.requestFailed(directory == nil ? "百度网盘已登录，但页面未显示可识别的容量。"
            : "百度网盘未完整显示目标目录，请检查网页是否为列表模式并刷新。")
    }

    @MainActor
    static func readPage(_ view: WKWebView, directory: String?) async throws -> Page? {
        let result: Any? = try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(script, arguments: ["directory": directory ?? ""],
                                     in: nil, in: .defaultClient) { continuation.resume(with: $0) }
        }
        guard let data = result as? [String: Any], let nickname = data["name"] as? String else { return nil }
        var page = Page(nickname: nickname)
        if let sizes = data["capacity"] as? [String], sizes.count == 2,
           let used = bytes(sizes[0]), let total = bytes(sizes[1]), total > 0 {
            page.capacity = CloudCapacity(used: used, total: total, displayName: nickname.isEmpty ? nil : nickname)
        }
        if let directory, let rows = data["rows"] as? [[String: String]] {
            var seen = Set<String>()
            page.entries = try rows.map { row in
                guard let name = row["name"], !name.isEmpty, name != ".", name != "..",
                      !name.contains("/"), seen.insert(name).inserted, let size = row["size"] else {
                    throw CloudError.invalidResponse
                }
                let folder = size == "-" || size == "--" || size.hasSuffix("个文件")
                let length = folder ? nil : bytes(size)
                guard folder || length != nil else { throw CloudError.invalidResponse }
                let path = (directory == "/" ? "/" : directory + "/") + name
                return CloudFileEntry(id: path, name: name, size: length, isDirectory: folder, token: nil)
            }
        }
        return page
    }

    private static func bytes(_ label: String) -> Int64? {
        let text = label.uppercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ",", with: "")
        let number = text.prefix { $0.isNumber || $0 == "." }
        let suffix = String(text.dropFirst(number.count))
        let units = ["", "K", "M", "G", "T", "P"]
        guard !suffix.isEmpty, let value = Double(number),
              let exponent = units.firstIndex(of: suffix.hasSuffix("B") ? String(suffix.dropLast()) : suffix) else {
            return nil
        }
        return Int64(exactly: (value * pow(1024, Double(exponent))).rounded())
    }

    private static let script = #"""
    if (location.origin !== 'https://pan.baidu.com' || !/^\/disk\/(main|home)\/?$/.test(location.pathname)) return {};
    const text = document.body.innerText;
    if (/^\s*(扫码登录|短信登录|账号登录|去登录|登录已失效)\s*$/m.test(text)) return {};
    if (!/全部文件|我的文件|我的网盘/.test(text) || !/回收站|新建文件夹/.test(text)) return {};
    const visible = el => el.getClientRects().length && getComputedStyle(el).visibility !== 'hidden';
    const result = {name:''};
    const rowSelector = '.wp-s-table__body-row, dd[data-file-key], tbody tr, [role="row"]';
    for (const el of document.querySelectorAll('.wp-s-header__user-name, .wp-s-header__user-name-text, .user-name, .user-info-name, .username, .nickname')) {
        if (!visible(el) || el.closest(rowSelector)) continue;
        const name = el.innerText?.trim();
        if (name && name.length <= 64 && !name.includes('\n')) { result.name = name; break; }
    }
    if (!directory) {
        for (const el of document.querySelectorAll('[class*="capacity"], [class*="storage"], [class*="quota"], [class*="aside-space"], aside, nav')) {
            if (!visible(el) || el.closest(rowSelector)) continue;
            const match = el.innerText.match(/([\d,.]+\s*(?:[KMGTPE]B?|B))\s*\/\s*([\d,.]+\s*(?:[KMGTPE]B?|B))/i);
            if (match) { result.capacity = match.slice(1); break; }
        }
        return result;
    }
    const route = new URLSearchParams(location.hash.split('?')[1] || location.search);
    if ((route.get('path') || '/') !== directory) return result;
    const crumbs = document.querySelector('nav[aria-label="breadcrumb"], .wp-s-breadcrumb, .wp-breadcrumb, [class*="breadcrumb"]');
    if (directory !== '/' && !crumbs?.innerText.includes(directory.split('/').pop())) return result;
    if ([...document.querySelectorAll('[aria-busy="true"], .wp-s-loading-mask, .el-loading-mask')].some(visible)) return result;
    const list = [...document.querySelectorAll(rowSelector)].filter(el => visible(el) && !el.closest('thead') && !el.querySelector('[role="columnheader"]'));
    if (!list.length && !/暂无文件|文件夹为空|此文件夹是空的|还没有文件|空空如也|共\s*0\s*个文件/.test(text)) return result;
    const count = text.match(/共\s*([\d,]+)\s*个(?:文件|项目)/);
    if (count && Number(count[1].replaceAll(',', '')) !== list.length) return result;
    const rows = [];
    for (const row of list) {
        const label = row.querySelector('.wp-s-pan-file-list__name-title, .wp-s-pan-file-list__name-text, .filename, .file-name, [class*="file-name"], [class*="name-title"]');
        const name = label?.title || label?.innerText.trim();
        const size = row.querySelector('.file-size, [class*="file-size"], [class*="__size"]')?.innerText.trim()
            || row.innerText.split(/[\t\n]/).map(s=>s.trim()).find(s=>/^(-{1,2}|[\d,.]+\s*(?:[KMGTPE]B?|B))$/i.test(s));
        if (!name || !size) return result;
        rows.push({name,size});
    }
    result.rows = rows;
    return result;
    """#
}
