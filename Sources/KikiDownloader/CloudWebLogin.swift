import AppKit
import SwiftUI
import WebKit

enum XunleiWebCredentialError: LocalizedError {
    case missingToken, missingDevice

    var errorDescription: String? {
        switch self {
        case .missingToken: return "未检测到迅雷登录凭证，请确认网页已完成登录后重试。"
        case .missingDevice: return "未检测到迅雷登录设备信息，请刷新网页并重新登录后重试。"
        }
    }
}

@MainActor
final class CloudWebLoginModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    let webView: WKWebView
    @Published var address = "pan.quark.cn"
    @Published var error: String?
    @Published var checking = false
    @Published var canGoBack = false
    private(set) var pageLoaded = false
    private(set) var mainPageStatus: Int?
    private var started = false
    private var popups: [ObjectIdentifier: NSWindow] = [:]
    private var verification: Task<Void, Never>?
    private let provider: CloudProvider
    private let isBackgroundBrowser: Bool
    let webSessionID: UUID?

    init(provider: CloudProvider = .quark, webSessionID: UUID? = nil, persistentLogin: Bool = false,
         guestStore: WKWebsiteDataStore? = nil, isBackgroundBrowser: Bool = false) {
        self.provider = provider
        self.isBackgroundBrowser = isBackgroundBrowser
        let configuration = WKWebViewConfiguration()
        let supportsIsolation: Bool
        if #available(macOS 14, *) {
            supportsIsolation = [.aliyun, .xunlei, .baidu].contains(provider)
        } else {
            supportsIsolation = provider == .baidu
        }
        if supportsIsolation, persistentLogin || webSessionID != nil {
            let id = webSessionID ?? UUID()
            self.webSessionID = id
            if persistentLogin { CloudWebSessions.scheduleRemoval(id, provider: provider) }
            if #available(macOS 14, *) {
                configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
            } else {
                configuration.websiteDataStore = CloudWebSessions.temporaryBaiduStore(id)
            }
        } else {
            self.webSessionID = nil
            configuration.websiteDataStore = guestStore ?? .nonPersistent()
        }
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        address = provider.webHost
        webView.navigationDelegate = self
        if isBackgroundBrowser {
            webView.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        } else {
            webView.uiDelegate = self
        }
    }

    func start(page: URL? = nil) {
        guard !started else { return }
        started = true
        let address: String
        switch provider {
        case .aliyun: address = "https://www.alipan.com/drive"
        case .baidu: address = BaiduProvider.home
        case .mobile: address = "https://yun.139.com/w/"
        case .tianyi: address = "https://cloud.189.cn/web/"
        default: address = provider.referer
        }
        webView.load(URLRequest(url: page ?? URL(string: address)!))
    }

    private func verifyBaidu(accounts: CloudAccounts) async throws -> CloudAccount {
        let notReady = CloudError.requestFailed("未确认百度网盘登录状态，请完成登录并等待个人网盘加载后重试。")
        guard let id = webSessionID, pageLoaded, !webView.isLoading,
              let url = webView.url, url.scheme == "https", url.host == provider.webHost,
              ["/disk/main", "/disk/home"].contains(url.path) else { throw notReady }
        guard let nickname = try await BaiduDriveClient.readPage(webView, directory: nil)?.nickname,
              pageLoaded, !webView.isLoading, webView.url == url else { throw notReady }
        let names = Set(accounts.accounts.filter { $0.cloud == .baidu }.map(\.name))
        var name = nickname
        var number = 1
        while name.isEmpty || names.contains(name) {
            name = nickname.isEmpty ? "百度账号 \(number)" : "\(nickname)（\(number + 1)）"
            number += 1
        }
        return CloudAccount(id: "baidu-\(id.uuidString)", name: name, cookies: [],
                            provider: .baidu, baiduWebSessionID: id)
    }

    func verify(accounts: CloudAccounts, onSuccess: @escaping () -> Void) {
        guard !checking else { return }
        checking = true
        error = nil
        verification = Task { @MainActor in
            do {
                let account: CloudAccount
                switch provider {
                case .baidu:
                    account = try await verifyBaidu(accounts: accounts)
                case .aliyun:
                    account = try await verifyAliyun(accounts: accounts)
                case .xunlei:
                    account = try await verifyXunlei(accounts: accounts)
                case .pikpak:
                    account = try await verifyPikPak(accounts: accounts)
                case .mobile:
                    let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                            continuation.resume(returning: $0)
                        }
                    }
                    let candidate = try await MobileProvider.verify(cookies: cookies, configuration: NetworkProxy.configuration())
                    let existing = accounts.accounts.first {
                        $0.cloud == .mobile && $0.mobileUserID == candidate.mobileUserID
                    }
                    let names = Set(accounts.accounts.filter { $0.cloud == .mobile }.map(\.name))
                    var number = 1
                    while names.contains("移动云盘账号 \(number)") { number += 1 }
                    account = CloudAccount(id: existing?.id ?? candidate.id,
                                           name: existing?.name ?? "移动云盘账号 \(number)",
                                           cookies: candidate.cookies, provider: .mobile,
                                           mobileUserID: candidate.mobileUserID)
                case .tianyi:
                    let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                            continuation.resume(returning: $0)
                        }
                    }
                    let candidate = try await TianyiProvider.verify(cookies: cookies, configuration: NetworkProxy.configuration())
                    let existing = accounts.accounts.first {
                        $0.cloud == .tianyi && $0.tianyiUserID == candidate.tianyiUserID
                    }
                    let names = Set(accounts.accounts.filter { $0.cloud == .tianyi }.map(\.name))
                    var number = 1
                    while names.contains("天翼云盘账号 \(number)") { number += 1 }
                    account = CloudAccount(id: existing?.id ?? candidate.id,
                                           name: existing?.name ?? "天翼云盘账号 \(number)",
                                           cookies: candidate.cookies, provider: .tianyi,
                                           tianyiUserID: candidate.tianyiUserID,
                                           tianyiSessionID: candidate.tianyiSessionID)
                case .pan115:
                    let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                            continuation.resume(returning: $0)
                        }
                    }
                    let candidate = try await Pan115Provider.verify(cookies: cookies, configuration: NetworkProxy.configuration())
                    let existing = accounts.accounts.first {
                        $0.cloud == .pan115 && $0.pan115UserID == candidate.pan115UserID
                    }
                    let names = Set(accounts.accounts.filter { $0.cloud == .pan115 }.map(\.name))
                    var number = 1
                    while names.contains("115 网盘账号 \(number)") { number += 1 }
                    account = CloudAccount(id: existing?.id ?? candidate.id,
                                           name: existing?.name ?? "115 网盘账号 \(number)",
                                           cookies: candidate.cookies, provider: .pan115,
                                           pan115UserID: candidate.pan115UserID)
                case .quark, .uc:
                    let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                            continuation.resume(returning: $0)
                        }
                    }
                    try Task.checkCancellation()
                    let session = URLSession(configuration: NetworkProxy.configuration())
                    defer { session.invalidateAndCancel() }
                    account = try await provider.definition.verifyWebLogin(cookies: cookies, session: session)
                }
                try Task.checkCancellation()
                try accounts.add(account)
                if let id = webSessionID { CloudWebSessions.keep(id, provider: provider) }
                checking = false
                onSuccess()
            } catch is CancellationError {
                checking = false
            } catch {
                checking = false
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func verifyAliyun(accounts: CloudAccounts) async throws -> CloudAccount {
        guard let token = try await readAliyunToken(), !token.isEmpty else {
            throw CloudError.requestFailed("未检测到阿里云盘登录凭证，请确认登录后重试。")
        }
        let login = try await AliyunLoginClient().verify(accessToken: token)
        try Task.checkCancellation()
        let id = "aliyun:" + login.userID
        let existing = accounts.accounts.first { $0.id == id && $0.cloud == .aliyun }
        guard existing == nil || existing?.aliyunCredential != nil else {
            throw CloudError.requestFailed("已保存的阿里云盘账号缺少设备凭证，未覆盖原账号。")
        }
        var credential = try AliyunCredential.verified(login, previous: existing?.aliyunCredential)
        credential.webSessionID = webSessionID
        return CloudAccount(id: id, name: login.name, cookies: [], provider: .aliyun, aliyunCredential: credential)
    }

    private func verifyXunlei(accounts: CloudAccounts) async throws -> CloudAccount {
        var credential = try await readXunleiCredential()
        credential.webSessionID = webSessionID
        let id = "xunlei:" + credential.userID
        let existing = accounts.accounts.first { $0.id == id && $0.cloud == .xunlei }
        let names = Set(accounts.accounts.filter { $0.cloud == .xunlei }.map(\.name))
        var index = 1
        while names.contains("迅雷账号 \(index)") { index += 1 }
        let account = CloudAccount(id: id, name: existing?.name ?? "迅雷账号 \(index)", cookies: [],
                                   provider: .xunlei, xunleiCredential: credential)
        try await XunleiDriveService(account: account, configuration: NetworkProxy.configuration()).verify()
        return account
    }

    private func verifyPikPak(accounts: CloudAccounts) async throws -> CloudAccount {
        let credential = try await readPikPakCredential()
        let existing = accounts.accounts.first {
            $0.cloud == .pikpak && $0.pikPakCredential?.userID == credential.userID
        }
        let names = Set(accounts.accounts.filter { $0.cloud == .pikpak }.map(\.name))
        var index = 1
        while names.contains("PikPak 账号 \(index)") { index += 1 }
        let account = CloudAccount(id: existing?.id ?? "pikpak:\(UUID().uuidString)",
                                   name: existing?.name ?? "PikPak 账号 \(index)", cookies: [],
                                   provider: .pikpak, pikPakCredential: credential)
        try await PikPakDriveService(account: account, configuration: NetworkProxy.configuration()).verify()
        return account
    }

    func readPikPakCredential() async throws -> PikPakCredential {
        guard let url = webView.url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "mypikpak.com" else {
            throw CloudError.requestFailed("请先在 PikPak 网页完成登录和必要的安全验证。")
        }
        let script = """
        (() => {
          if (location.protocol !== 'https:' || location.hostname !== 'mypikpak.com')
            return {reason: 'origin'};
          const client = 'YUMx5nI8ZU8Ap8pm';
          const read = key => localStorage.getItem(key) || sessionStorage.getItem(key) || '';
          let selected = read('current_sub').trim();
          if (selected.startsWith('"')) {
            try { selected = JSON.parse(selected); } catch { return {reason: 'identity'}; }
            if (typeof selected !== 'string') return {reason: 'identity'};
          }
          const specific = selected ? read('credentials_' + client + '@' + selected) : '';
          const raw = specific || read('credentials_' + client);
          if (!raw) return {reason: 'token'};
          let root;
          try { root = JSON.parse(raw); } catch { return {reason: 'token'}; }
          const matches = [];
          let mismatch = false;
          function collect(node, identity, depth) {
            if (depth > 4 || node == null) return;
            if (typeof node === 'string') {
              try { collect(JSON.parse(node), identity, depth + 1); } catch {}
              return;
            }
            if (Array.isArray(node)) {
              node.forEach(value => collect(value, identity, depth + 1));
              return;
            }
            if (typeof node !== 'object') return;
            const declared = node.sub || node.user_id || node.userId || '';
            if (typeof declared !== 'string') { mismatch = true; return; }
            if (identity && declared && identity !== declared) { mismatch = true; return; }
            const bound = declared || identity;
            const owner = node.client_id || node.clientId || '';
            if (owner && owner !== client) { mismatch = true; return; }
            const token = [node.access_token, node.accessToken]
              .find(value => typeof value === 'string' && value.trim());
            if (token) {
              const refresh = [node.refresh_token, node.refreshToken]
                .find(value => typeof value === 'string' && value.trim());
              matches.push({userID: bound, accessToken: token.trim(),
                            refreshToken: refresh ? refresh.trim() : '',
                            deviceID: node.device_id || node.deviceId || ''});
            }
            for (const key of ['credentials', 'data', 'auth', 'value', 'token']) {
              if (node[key] && node[key] !== token) collect(node[key], bound, depth + 1);
            }
          }
          collect(root, specific ? selected : '', 0);
          if (mismatch || matches.length !== 1) return {reason: 'identity'};
          const match = matches[0];
          if (!match.userID || (selected && match.userID !== selected)) return {reason: 'identity'};
          const rawDevice = (typeof match.deviceID === 'string' && match.deviceID.trim())
            || (read('deviceid') || read('_deviceid')).trim();
          const device = rawDevice.split('.').pop().slice(0, 32);
          if (!device) return {reason: 'device'};
          let captcha = '';
          try {
            const value = JSON.parse(read('captcha_' + client) || 'null');
            if (value) {
              const owner = value.sub || value.user_id || '';
              if (owner && owner !== match.userID) return {reason: 'identity'};
              const token = value.captcha_token || value.token || '';
              if (typeof token !== 'string') return {reason: 'verification'};
              if (!value.expires_at || Date.parse(value.expires_at) > Date.now()) captcha = token;
            }
          } catch { return {reason: 'verification'}; }
          return {userID: match.userID, accessToken: match.accessToken,
                  refreshToken: match.refreshToken, deviceID: device, captchaToken: captcha, reason: ''};
        })()
        """
        guard let values = try await webView.evaluateJavaScript(script) as? [String: String] else {
            throw CloudError.invalidResponse
        }
        switch values["reason"] {
        case "token":
            throw CloudError.requestFailed("未检测到 PikPak 登录凭证，请完成网页登录后重试。")
        case "device":
            throw CloudError.requestFailed("未检测到 PikPak 登录设备信息，请刷新网页后重试。")
        case "verification":
            throw CloudError.requestFailed("PikPak 网页验证信息异常，请完成验证后重试。")
        case "identity", "origin":
            throw CloudError.requestFailed("无法确认 PikPak 账号身份，请重新登录。")
        case "": break
        default: throw CloudError.invalidResponse
        }
        guard let userID = values["userID"], !userID.isEmpty,
              let accessToken = values["accessToken"], !accessToken.isEmpty,
              let deviceID = values["deviceID"], !deviceID.isEmpty,
              [userID, accessToken, deviceID, values["captchaToken"] ?? "",
               values["refreshToken"] ?? ""].allSatisfy({ value in
                  value.unicodeScalars.allSatisfy {
                      !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
                  }
              }) else {
            throw CloudError.requestFailed("无法确认 PikPak 账号身份，请重新登录。")
        }
        return PikPakCredential(userID: userID, accessToken: accessToken, deviceID: deviceID,
                                captchaToken: values["captchaToken"].flatMap { $0.isEmpty ? nil : $0 },
                                refreshToken: values["refreshToken"].flatMap { $0.isEmpty ? nil : $0 })
    }

    func readXunleiCredential() async throws -> XunleiCredential {
        guard let url = webView.url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "pan.xunlei.com" else {
            throw CloudError.requestFailed("请先在迅雷云盘网页完成登录和必要的安全验证。")
        }
        let script = """
        (() => {
          if (location.protocol !== 'https:' || location.hostname !== 'pan.xunlei.com')
            return {reason: 'origin'};
          const read = key => localStorage.getItem(key) || sessionStorage.getItem(key) || '';
          const client = 'Xqp0kJBXWhwaTpB6';
          let selected = read('current_sub').trim();
          if (selected.startsWith('"')) {
            try { selected = JSON.parse(selected); } catch { return {reason: 'identity'}; }
            if (typeof selected !== 'string') return {reason: 'identity'};
          }
          const specific = selected ? read('credentials_' + client + '@' + selected) : '';
          const raw = specific || read('credentials_' + client);
          if (!raw) return {reason: 'token'};
          let root;
          try { root = JSON.parse(raw); } catch { return {reason: 'token'}; }
          const matches = [];
          let mismatch = false;
          function collect(node, identity, depth) {
            if (depth > 4 || node == null) return;
            if (typeof node === 'string') {
              try { collect(JSON.parse(node), identity, depth + 1); } catch {}
              return;
            }
            if (Array.isArray(node)) {
              node.forEach(value => collect(value, identity, depth + 1));
              return;
            }
            if (typeof node !== 'object') return;
            const declared = typeof node.sub === 'string' ? node.sub.trim() : '';
            if (identity && declared && identity !== declared) { mismatch = true; return; }
            const bound = declared || identity;
            const owner = node.client_id || node.clientId || '';
            if (owner && owner !== client) { mismatch = true; return; }
            const token = [node.access_token, node.accessToken, node.token]
              .find(value => typeof value === 'string' && value.trim() &&
                     !['{', '[', '"'].includes(value.trim()[0]));
            if (token) {
              const refresh = [node.refresh_token, node.refreshToken]
                .find(value => typeof value === 'string' && value.trim());
              matches.push({userID: bound, accessToken: token.trim(),
                            refreshToken: refresh ? refresh.trim() : ''});
            }
            for (const key of ['credentials', 'data', 'auth', 'value', 'token']) {
              if (node[key] && node[key] !== token) collect(node[key], bound, depth + 1);
            }
          }
          collect(root, specific ? selected : '', 0);
          if (mismatch || matches.length > 1) return {reason: 'identity'};
          if (!matches.length) return {reason: 'token'};
          const match = matches[0];
          if (!match.userID || (selected && match.userID !== selected)) return {reason: 'identity'};
          const device = read('deviceid').trim();
          if (!device) return {reason: 'device'};
          let captcha = '';
          try {
            const value = JSON.parse(read('captcha_' + client) || 'null');
            if (value && typeof value.token === 'string' &&
                (!value.expires_at || Date.parse(value.expires_at) > Date.now())) captcha = value.token;
          } catch { return {reason: 'verification'}; }
          return {userID: match.userID, accessToken: match.accessToken,
                  refreshToken: match.refreshToken, deviceID: device, captchaToken: captcha, reason: ''};
        })()
        """
        guard let values = try await webView.evaluateJavaScript(script) as? [String: String] else {
            throw CloudError.invalidResponse
        }
        switch values["reason"] {
        case "token":
            throw XunleiWebCredentialError.missingToken
        case "device":
            throw XunleiWebCredentialError.missingDevice
        case "verification":
            throw CloudError.requestFailed("迅雷网页安全验证信息异常，请刷新网页并完成验证后重试。")
        case "identity", "origin":
            throw CloudError.requestFailed("未能确认迅雷账号身份，请完成网页登录后重试。")
        case "": break
        default: throw CloudError.invalidResponse
        }
        guard
              let userID = values["userID"], !userID.isEmpty,
              let accessToken = values["accessToken"], !accessToken.isEmpty,
              let deviceID = values["deviceID"], !deviceID.isEmpty,
              [userID, accessToken, deviceID, values["captchaToken"] ?? "",
               values["refreshToken"] ?? ""].allSatisfy({ value in
                  value.unicodeScalars.allSatisfy {
                      !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
                  }
              }) else {
            throw CloudError.requestFailed("未能确认迅雷账号身份，请完成网页登录后重试。")
        }
        let captcha = values["captchaToken"].flatMap { $0.isEmpty ? nil : $0 }
        let refreshToken = values["refreshToken"].flatMap { $0.isEmpty ? nil : $0 }
        return XunleiCredential(userID: userID, accessToken: accessToken,
                                deviceID: deviceID, captchaToken: captcha, refreshToken: refreshToken)
    }

    func clearRejectedXunleiVerification(_ previousToken: String?) async throws -> Bool {
        guard let url = webView.url, url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "pan.xunlei.com" else {
            throw CloudError.requestFailed("迅雷网页地址已变化，未更新验证信息。")
        }
        let tokenData = try JSONSerialization.data(withJSONObject: [previousToken ?? ""])
        guard let tokenArgument = String(data: tokenData, encoding: .utf8) else { throw CloudError.invalidResponse }
        let script = """
        (() => {
        const previousToken = \(tokenArgument)[0];
        const key = 'captcha_Xqp0kJBXWhwaTpB6';
        const entries = [];
        for (const storage of [localStorage, sessionStorage]) {
          const raw = storage.getItem(key);
          if (!raw) continue;
          let value;
          try { value = JSON.parse(raw); } catch { return false; }
          if (!value || typeof value.token !== 'string') return false;
          const expiry = value.expires_at ? Date.parse(value.expires_at) : null;
          const expired = expiry !== null && (!Number.isFinite(expiry) || expiry <= Date.now());
          if (value.token !== previousToken && !expired) return false;
          entries.push(storage);
        }
        for (const storage of entries) storage.removeItem(key);
        return true;
        })()
        """
        guard let cleared = try await webView.evaluateJavaScript(script) as? Bool else {
            throw CloudError.invalidResponse
        }
        return cleared
    }

    func readAliyunToken(excluding previousToken: String? = nil) async throws -> String? {
        guard let url = webView.url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), ["www.alipan.com", "www.aliyundrive.com"].contains(host) else {
            return nil
        }
        let script = """
        (() => {
          if (location.protocol !== 'https:' ||
              !['www.alipan.com', 'www.aliyundrive.com'].includes(location.hostname)) return [];
          function token(value, depth) {
            if (!value || depth > 4) return '';
            if (typeof value === 'string') {
              try { return token(JSON.parse(value), depth + 1); } catch { return ''; }
            }
            if (typeof value !== 'object') return '';
            const access = value.access_token || value.accessToken;
            if (typeof access === 'string' && access.trim()) return access.trim();
            for (const key of ['credentials', 'token', 'data', 'tokenInfo']) {
              const found = token(value[key], depth + 1);
              if (found) return found;
            }
            return '';
          }
          const tokens = [];
          for (const store of [window.sessionStorage, window.localStorage]) {
            for (const key of ['token', 'aliyundrive_token', 'aliyun_token', 'token_v2', 'openToken']) {
              const found = token(store.getItem(key), 0);
              if (found && !tokens.includes(found)) tokens.push(found);
            }
          }
          return tokens;
        })()
        """
        guard let tokens = try await webView.evaluateJavaScript(script) as? [String] else {
            throw CloudError.invalidResponse
        }
        return tokens.first(where: { $0 != previousToken }) ?? tokens.first
    }

    func close() {
        verification?.cancel()
        webView.stopLoading()
        let windows = Array(popups.values)
        popups.removeAll()
        for window in windows { window.close() }
    }

    func recordBaiduRead(_ operation: BaiduPageDiagnostic.Operation, result: BaiduPageDiagnostic.Result) {
        ResponseDiagnostics.shared.record(BaiduPageDiagnostic(
            operation: operation, page: BaiduPageKind(webView.url), status: mainPageStatus,
            result: Task.isCancelled ? .cancelled : result
        ))
    }

    func allowsNavigation(to url: URL, mainFrame: Bool) -> Bool {
        if url.absoluteString == "about:blank" { return true }
        guard url.scheme == "https" else { return false }
        guard isBackgroundBrowser, mainFrame else { return true }
        guard url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased() else { return false }
        return host == provider.domain || host.hasSuffix("." + provider.domain)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let mainFrame = navigationAction.targetFrame?.isMainFrame != false
        guard let url = navigationAction.request.url, allowsNavigation(to: url, mainFrame: mainFrame),
              !(isBackgroundBrowser && navigationAction.shouldPerformDownload) else {
            error = isBackgroundBrowser ? "无法打开此网盘页面跳转。" : "无法打开此登录跳转，请尝试网页中提供的其他登录方式。"
            decisionHandler(.cancel)
            return
        }
        if mainFrame, webView === self.webView { error = nil }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if isBackgroundBrowser, navigationResponse.isForMainFrame {
            mainPageStatus = (navigationResponse.response as? HTTPURLResponse)?.statusCode
        }
        if isBackgroundBrowser, navigationResponse.isForMainFrame,
           let url = navigationResponse.response.url, !allowsNavigation(to: url, mainFrame: true) {
            error = "页面跳转到了网盘以外的网站。"
            decisionHandler(.cancel)
            return
        }
        if navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse,
           response.statusCode >= 400 {
            error = "登录网页暂时不可用（HTTP \(response.statusCode)），请稍后刷新重试。"
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === self.webView { pageLoaded = false }
        updateAddress(for: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView { pageLoaded = true }
        updateAddress(for: webView)
    }

    private func updateAddress(for webView: WKWebView) {
        if webView === self.webView {
            address = webView.url?.host ?? provider.webHost
            canGoBack = webView.canGoBack
        } else {
            popups[ObjectIdentifier(webView)]?.title = webView.url?.host ?? "登录"
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    private func report(_ error: Error) {
        let nsError = error as NSError
        guard nsError.domain != NSURLErrorDomain || nsError.code != NSURLErrorCancelled else { return }
        self.error = "登录网页加载失败：\(error.localizedDescription)"
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 640), configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        let window = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "登录"
        window.contentView = popup
        window.delegate = self
        window.isReleasedWhenClosed = false
        popups[ObjectIdentifier(popup)] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.removeValue(forKey: ObjectIdentifier(webView))?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let webView = window.contentView as? WKWebView else { return }
        popups.removeValue(forKey: ObjectIdentifier(webView))
    }
}

private struct CloudLoginWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct CloudWebLoginView: View {
    @ObservedObject var accounts: CloudAccounts
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: CloudWebLoginModel
    private let provider: CloudProvider

    private let page: URL?

    init(accounts: CloudAccounts, provider: CloudProvider = .quark, page: URL? = nil, webSessionID: UUID? = nil) {
        self.accounts = accounts
        self.provider = provider
        self.page = page
        _model = StateObject(wrappedValue: CloudWebLoginModel(provider: provider, webSessionID: webSessionID,
            persistentLogin: page == nil && [.aliyun, .xunlei, .baidu].contains(provider)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(page == nil ? "\(provider.title)网页登录" : "\(provider.title) · \(accounts.account(for: provider)?.name ?? "访客")")
                .font(.title2.bold())
            if page == nil {
                Text("请在网页中选择登录方式，完成后点击「验证并添加」。")
                    .foregroundStyle(.secondary)
            } else {
                Text("仅支持网页浏览，不创建下载任务。")
            }
            if provider == .baidu, #unavailable(macOS 14) {
                Text("macOS 13 重启应用后需要重新登录。").font(.caption)
            }
            if provider == .xunlei {
                Text("如网页要求安全验证，请先在网页中完成。登录凭证可用时会尝试自动续期。")
                    .font(.caption).foregroundStyle(.secondary)
                if model.webSessionID != nil {
                    Text("此账号的网页会话会隔离保存在本机；安全验证过期时可能需要重新登录。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if provider == .pikpak {
                Text("如网页要求安全验证，请先在网页中完成。登录过期后需重新登录原账号。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if provider == .aliyun, model.webSessionID != nil {
                Text("此账号的网页会话会隔离保存在本机，用于尝试自动续期。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("后退") { model.webView.goBack() }.disabled(!model.canGoBack)
                Button("刷新") { model.webView.reload() }
                Text(model.address).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
            }
            CloudLoginWebView(webView: model.webView)
            if let error = model.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button(page == nil ? "取消" : "关闭") { dismiss() }
                Spacer()
                if model.checking { ProgressView().controlSize(.small) }
                if page == nil {
                    Button("验证并添加") {
                        model.verify(accounts: accounts) { dismiss() }
                    }
                    .disabled(model.checking)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 760, minHeight: 620)
        .onAppear { model.start(page: page) }
        .onDisappear {
            model.close()
            if let id = model.webSessionID {
                CloudWebSessions.cleanupLater(id, accounts: accounts, provider: provider)
            }
        }
    }
}
