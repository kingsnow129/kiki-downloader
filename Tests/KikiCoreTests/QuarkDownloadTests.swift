import Combine
import Foundation
import Testing
@testable import KikiDownloader

private final class ShareAssetProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/connection-failure" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let cookie = request.value(forHTTPHeaderField: "Cookie")
        let validHostAndCookie = (url.host == "assets.example.test" && cookie == nil)
            || (url.host == "dl-pc-zb.drive.quark.cn" && cookie?.contains("__pus=test-auth") == true
                && cookie?.contains("pan-only") == false && cookie?.contains("expired") == false)
            || (url.host == "download.cloud.189.cn" && cookie?.contains("COOKIE_LOGIN_USER=rotated") == true)
        let validIdentity = [CloudProvider.quark, .uc, .aliyun, .xunlei, .pikpak, .tianyi, .pan115].contains { provider in
            request.value(forHTTPHeaderField: "Referer") == provider.referer
                && request.value(forHTTPHeaderField: "User-Agent") == provider.userAgent
        }
        let valid = url.scheme == "https" && validHostAndCookie && validIdentity
        let sessionMissing = url.path == "/needs-session" && cookie?.contains("__puus=session-test") != true
        if valid, url.path == "/redirect" {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": "https://assets.example.test/copied"])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://assets.example.test/copied")!),
                                redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if valid, ["/copied", "/slow"].contains(url.path),
           request.value(forHTTPHeaderField: "Range") == "bytes=3-",
           request.value(forHTTPHeaderField: "If-Range") == "\"v1\"" {
            let data = Data("tent".utf8)
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Length": "4", "Content-Range": "bytes 3-6/7",
                                                          "ETag": "\"v1\""])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if valid, url.path == "/slow" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Length": "7", "ETag": "\"v1\""])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("con".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let status = valid ? (url.path == "/forbidden" ? 403 : url.path == "/rejected" || sessionMissing ? 412 : 200)
            : (url.host == "dl-pc-zb.drive.quark.cn" ? 412 : 400)
        let data = Data((status == 200 ? "content" : "").utf8)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SchedulingProtocol: URLProtocol {
    private static let stateLock = NSLock()
    private static var requests: [String: [String]] = [:]
    private static var active: [String: Set<UUID>] = [:]
    private static var accelerated: Set<String> = []
    private static var warmed: Set<String> = []
    private static var halfStalled: Set<String> = []
    /// false: a request still has to be dropped; true: it was dropped.
    private static var drops: [String: Bool] = [:]

    static func dropOne(_ key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        drops[key] = false
    }

    static func dropped(_ key: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return drops[key] == true
    }
    private var ordinal = 0
    private let lock = NSLock()
    private let identifier = UUID()
    private var stopped = false
    private var offset = 0
    private var requestStart = 0
    private var end = 0
    private var key = ""
    private var slow = false

    static func snapshot(_ key: String) -> ([String], Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (requests[key] ?? [], active[key]?.count ?? 0)
    }

    static func clear(_ key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        requests[key] = nil
        active[key] = nil
        accelerated.remove(key)
        warmed.remove(key)
        halfStalled.remove(key)
        drops[key] = nil
    }

    static func stallHalf(_ key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        warmed.remove(key)
        halfStalled.insert(key)
    }

    static func accelerate(_ key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        accelerated.insert(key)
    }

    static func setWarm(_ key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        warmed.insert(key)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path.hasPrefix("/scheduler-") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let range = request.value(forHTTPHeaderField: "Range") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let total = (url.path.contains("-slow-") ? 16 : 200) * 1024 * 1024
        let parts = range.dropFirst(6).split(separator: "-")
        guard parts.count == 2, let first = Int(parts[0]), let last = Int(parts[1]),
              first >= 0, last >= first, last < total else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
            "Content-Length": "\(last - first + 1)",
            "Content-Range": "bytes \(first)-\(last)/\(total)", "ETag": "\"v1\""
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if range == "bytes=0-0" {
            client?.urlProtocol(self, didLoad: Data([0]))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        key = url.path
        offset = first
        requestStart = first
        end = last
        slow = key.contains("-slow-") && first < total / 4
        Self.stateLock.lock()
        ordinal = Self.requests[key, default: []].count
        Self.requests[key, default: []].append(range)
        Self.active[key, default: []].insert(identifier)
        Self.stateLock.unlock()
        send()
    }

    private func send() {
        Self.stateLock.lock()
        let fast = Self.accelerated.contains(key)
        let warm = Self.warmed.contains(key)
        let stalled = Self.halfStalled.contains(key) ? (ordinal % 2 == 0 ? 2_048 : 8) : nil
        Self.stateLock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + (fast ? 0.005 : 0.5)) { [self] in
            lock.lock()
            let running = !stopped
            lock.unlock()
            guard running else { return }
            Self.stateLock.lock()
            let drop = ordinal == 1 && offset > requestStart && Self.drops[key] == false
            if drop {
                Self.drops[key] = true
                Self.active[key]?.remove(identifier)
            }
            Self.stateLock.unlock()
            if drop {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let count = min(fast ? 512 * 1024 : stalled ?? (warm ? 8_192 : slow ? 1_024
                            : key.contains("-slow-") ? 100_000 : 1_024),
                            end - offset + 1)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x5a, count: count))
            offset += count
            if offset > end {
                Self.stateLock.lock()
                Self.active[key]?.remove(identifier)
                Self.stateLock.unlock()
                client?.urlProtocolDidFinishLoading(self)
            } else {
                send()
            }
        }
    }

    override func stopLoading() {
        lock.lock()
        stopped = true
        lock.unlock()
        Self.stateLock.lock()
        Self.active[key]?.remove(identifier)
        Self.stateLock.unlock()
    }
}

private final class LinkPoolProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var requests: [(URL, String, String?)] = []
    static let total = 200 * 1024 * 1024
    private let lock = NSLock()
    private var stopped = false

    static func recorded(for marker: String) -> [(URL, String, String?)] {
        lock.lock()
        defer { lock.unlock() }
        return requests.filter { $0.0.path.contains(marker) }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.hasPrefix("/pool-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let range = request.value(forHTTPHeaderField: "Range") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        Self.lock.lock()
        Self.requests.append((url, range, request.value(forHTTPHeaderField: "Cookie")))
        Self.lock.unlock()
        let parts = range.dropFirst(6).split(separator: "-")
        guard parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]),
              start >= 0, end >= start, end < Self.total else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let candidate = url.query != "link=1"
        let canonicalPath = url.path.contains("-scoped") ? String(url.path.dropLast(2)) : url.path
        let canonical = URL(string: "https://assets.example.test\(canonicalPath)"
                            + (url.path.contains("-different") && candidate ? "?different" : ""))!
        let validator = url.path.contains("-version") && candidate ? "\"v2\"" : "\"v1\""
        let status = url.path.contains("-limited") && candidate ? 429 : 206
        let response = HTTPURLResponse(url: canonical, statusCode: status, httpVersion: nil, headerFields: [
            "Content-Length": "\(end - start + 1)",
            "Content-Range": "bytes \(start)-\(end)/\(Self.total)",
            "ETag": validator
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 206, range != "bytes=0-0", url.path.contains("-switch") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in
                lock.lock()
                let active = !stopped
                lock.unlock()
                if active {
                    client?.urlProtocol(self, didLoad: Data(repeating: 0x5a, count: min(3 * 1024 * 1024, end - start + 1)))
                }
            }
        } else if status == 206 {
            client?.urlProtocol(self, didLoad: Data(repeating: 0x5a, count: min(16_384, end - start + 1)))
        }
        if range == "bytes=0-0" { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}

private final class PlaybackCloudProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var ranges: [String] = []
    private let lock = NSLock()
    private var stopped = false
    private static let total = 16 * 1024 * 1024
    static let expectedData: Data = {
        var data = Data((0..<256).map { UInt8($0) })
        while data.count < total {
            let copy = data
            data.append(copy)
        }
        return data
    }()

    static func recordedRanges() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return ranges
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.hasPrefix("/playback") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let validHeaders = CloudProvider.allCases.contains {
            request.value(forHTTPHeaderField: "Referer") == $0.referer
                && request.value(forHTTPHeaderField: "User-Agent") == $0.userAgent
        }
        guard validHeaders else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let cookie = request.value(forHTTPHeaderField: "Cookie")
        guard (url.host == "dl-pc-zb.drive.quark.cn" && cookie?.contains("__pus=test-auth") == true)
                || (url.host == "assets.example.test" && cookie == nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let range = request.value(forHTTPHeaderField: "Range")
        let validator = url.path == "/playback-new-link" ? "\"v2\"" : "\"v1\""
        let rejected = url.path == "/playback-rejected" && range != nil && range != "bytes=0-0"
        let limited = url.path == "/playback-probe-429" && range == "bytes=0-0"
        let expired = url.path == "/playback-expired" && range != nil && range != "bytes=0-0"
        if rejected || limited || expired {
            let response = HTTPURLResponse(url: url, statusCode: rejected ? 412 : limited ? 429 : 403, httpVersion: nil,
                                           headerFields: ["Content-Length": "0"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var start = 0
        var end = Self.total - 1
        if let range, url.path != "/playback-no-range" {
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, let first = Int(parts[0]), let last = Int(parts[1]),
                  first >= 0, last >= first, last < Self.total,
                  request.value(forHTTPHeaderField: "If-Range") == validator
                    || (range == "bytes=0-0" && request.value(forHTTPHeaderField: "If-Range") == nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            start = first
            end = last
            Self.lock.lock()
            Self.ranges.append(range)
            Self.lock.unlock()
        }
        let partial = range != nil && url.path != "/playback-no-range"
        var headers = ["Content-Length": "\(end - start + 1)", "ETag": validator]
        if partial {
            let total = url.path == "/playback-wrong-range" ? Self.total - 1 : Self.total
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        let responseURL = url.path == "/playback-changed-resource" && partial && range != "bytes=0-0"
            ? URL(string: "\(url.absoluteString)?different-file")! : url
        let response = HTTPURLResponse(url: responseURL, statusCode: partial ? 206 : 200,
                                       httpVersion: nil, headerFields: headers)!
        if url.path == "/playback-delayed-probe", range == "bytes=0-0" {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [self] in
                lock.lock()
                let active = !stopped
                lock.unlock()
                guard active else { return }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                send(from: start, through: end)
            }
        } else {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            send(from: start, through: end)
        }
    }

    private func send(from offset: Int, through end: Int) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) { [self] in
            lock.lock()
            let active = !stopped
            lock.unlock()
            guard active else { return }
            let count = min(16_384, end - offset + 1)
            let data = Data((0..<count).map { UInt8((offset + $0) % 256) })
            client?.urlProtocol(self, didLoad: data)
            if offset + count > end {
                client?.urlProtocolDidFinishLoading(self)
            } else {
                send(from: offset + count, through: end)
            }
        }
    }

    override func stopLoading() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}

private actor FakeShareService: CloudDownloadService {
    enum BeginFailure { case none, capacity, ambiguous, http, throttled }
    enum AlternateMode { case same, success, rejected, error }
    enum RefreshMode { case failure, success }
    var directForbidden = false
    var directFailure = false
    var beginFailure: BeginFailure = .none
    var failPoll = false
    var failCleanup = false
    var delaySource = false
    var delayBegin = false
    var failStored = false
    var failStoredLink = false
    var failStoredConnection = false
    var slowStored = false
    var rejectStoredDownload = false
    var alternateMode: AlternateMode = .same
    var refreshMode: RefreshMode = .failure
    var needsSession = false
    var delayRefresh = false
    var sourceFailures = 0
    var sourceRateFailures = 0
    var directRateFailures = 0
    var delayCleanup = false
    var delayFolder = false
    var returnedCopyID = "copied-file"
    var assetHost = "assets.example.test"
    var playbackPath: String?
    var poolPath: String?
    var sourceFileID: String?
    var sourceCalls = 0
    var directCalls = 0
    var beginCalls = 0
    var folderCalls = 0
    var folderNames: [String] = []
    var sharedFolderID: String?
    var cleanupInProgress = false
    var beginDuringCleanup = false
    var pollCalls = 0
    var storedCalls = 0
    var storedDirectoryIDs: [String?] = []
    var alternateCalls = 0
    var refreshCalls = 0
    var deletedIDs: [String] = []
    private var folderHeld = false
    private var beginHeld = false
    private var cleanupHeld = false
    private var folderWaiter: CheckedContinuation<Void, Never>?
    private var beginWaiter: CheckedContinuation<Void, Never>?
    private var cleanupWaiter: CheckedContinuation<Void, Never>?

    func usePlaybackPath(_ path: String) { playbackPath = path }
    func usePoolPath(_ path: String) { poolPath = path }
    func downloadCookie(for url: URL) async throws -> CloudScopedDownloadCookie? {
        guard url.path.contains("-cookie") || url.path.contains("-scoped"),
              let host = url.host, let query = url.query else { return nil }
        return CloudScopedDownloadCookie(name: "session", value: query.replacingOccurrences(of: "=", with: ""),
                                         host: host, path: url.path)
    }
    func useSourceFileID(_ fileID: String) { sourceFileID = fileID }
    func holdFolder() { folderHeld = true }
    func holdBegin() { beginHeld = true }
    func releaseFolder() {
        folderHeld = false
        folderWaiter?.resume()
        folderWaiter = nil
    }
    func releaseBegin() {
        beginHeld = false
        beginWaiter?.resume()
        beginWaiter = nil
    }
    func holdCleanup() { cleanupHeld = true }
    func releaseCleanup() {
        cleanupHeld = false
        cleanupWaiter?.resume()
        cleanupWaiter = nil
    }

    func configure(directForbidden: Bool = false, directFailure: Bool = false,
                   beginFailure: BeginFailure = .none, failPoll: Bool = false,
                   failCleanup: Bool = false, delaySource: Bool = false,
                   delayBegin: Bool = false, failStored: Bool = false, failStoredLink: Bool = false,
                   delayCleanup: Bool = false,
                   returnedCopyID: String = "copied-file", assetHost: String = "assets.example.test",
                   rejectStoredDownload: Bool = false, alternateMode: AlternateMode = .same,
                   needsSession: Bool = false, refreshMode: RefreshMode = .failure, delayRefresh: Bool = false,
                   sourceFailures: Int = 0, failStoredConnection: Bool = false, sourceRateFailures: Int = 0,
                   directRateFailures: Int = 0, slowStored: Bool = false, delayFolder: Bool = false) {
        self.directForbidden = directForbidden
        self.directFailure = directFailure
        self.beginFailure = beginFailure
        self.failPoll = failPoll
        self.failCleanup = failCleanup
        self.delaySource = delaySource
        self.delayBegin = delayBegin
        self.failStored = failStored
        self.failStoredLink = failStoredLink
        self.failStoredConnection = failStoredConnection
        self.rejectStoredDownload = rejectStoredDownload
        self.alternateMode = alternateMode
        self.needsSession = needsSession
        self.refreshMode = refreshMode
        self.delayRefresh = delayRefresh
        self.sourceFailures = sourceFailures
        self.sourceRateFailures = sourceRateFailures
        self.directRateFailures = directRateFailures
        self.slowStored = slowStored
        self.delayCleanup = delayCleanup
        self.delayFolder = delayFolder
        self.returnedCopyID = returnedCopyID
        self.assetHost = assetHost
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        sourceCalls += 1
        if sourceRateFailures > 0 {
            sourceRateFailures -= 1
            throw RateLimitError(retryAfter: nil, message: "夸克响应提及请求频率")
        }
        if sourceFailures > 0 {
            sourceFailures -= 1
            throw URLError(.timedOut)
        }
        if delaySource { try await Task.sleep(nanoseconds: 2_000_000_000) }
        return CloudShareSource(shareID: share.id, fileID: sourceFileID ?? fileID, shareToken: "s", fileToken: "f")
    }
    func directLink(source: CloudShareSource) async throws -> URL {
        directCalls += 1
        if directRateFailures > 0 {
            directRateFailures -= 1
            throw RateLimitError(retryAfter: nil, message: "请求频繁")
        }
        if directFailure { throw CloudError.requestFailed("免转存不可用") }
        if let poolPath { return URL(string: "https://\(assetHost)\(poolPath)?link=\(directCalls)")! }
        return URL(string: "https://\(assetHost)\(playbackPath ?? (directForbidden ? "/forbidden" : "/direct"))")!
    }
    func createTemporaryDirectory(name: String) async throws -> String {
        folderCalls += 1
        folderNames.append(name)
        if folderHeld { await withCheckedContinuation { folderWaiter = $0 } }
        if delayFolder { try await Task.sleep(nanoseconds: 300_000_000) }
        guard name.hasPrefix("Kiki-") else { throw CloudError.invalidResponse }
        return "temporary-folder"
    }
    func sharedTemporaryDirectory(name: String) async throws -> String {
        if let sharedFolderID { return sharedFolderID }
        let id = try await createTemporaryDirectory(name: name)
        sharedFolderID = id
        return id
    }
    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        beginCalls += 1
        if cleanupInProgress { beginDuringCleanup = true }
        guard directoryID == "temporary-folder" else { throw CloudError.invalidResponse }
        if beginHeld { await withCheckedContinuation { beginWaiter = $0 } }
        if delayBegin { try await Task.sleep(nanoseconds: 300_000_000) }
        switch beginFailure {
        case .none: return "transfer-task"
        case .capacity: throw CloudServiceError.rejected(23017, "网盘空间不足")
        case .ambiguous: throw URLError(.timedOut)
        case .http: throw CloudServiceError.http(400, 31001)
        case .throttled: throw RateLimitError(retryAfter: nil, message: "请求频繁")
        }
    }
    func transferResult(taskID: String) async throws -> String {
        pollCalls += 1
        guard taskID == "transfer-task" else { throw CloudError.invalidResponse }
        if failPoll { throw URLError(.timedOut) }
        return returnedCopyID
    }
    func storedLink(fileID: String) async throws -> URL {
        storedCalls += 1
        if fileID == "missing-copy" { throw XunleiDriveService.MissingItem() }
        guard fileID == "copied-file" || fileID == "shared-file" else { throw CloudError.invalidResponse }
        if failStoredLink { throw CloudServiceError.http(400, 23018) }
        if let poolPath {
            let link = poolPath.contains("-duplicate") ? 1 : storedCalls
            let path = poolPath.contains("-scoped") ? "\(poolPath)-\(link)" : poolPath
            return URL(string: "https://\(assetHost)\(path)?link=\(link)")!
        }
        if let playbackPath { return URL(string: "https://\(assetHost)\(playbackPath)")! }
        let path = slowStored ? "slow" : failStoredConnection ? "connection-failure"
            : needsSession ? "needs-session" : rejectStoredDownload ? "rejected" : failStored ? "forbidden" : "copied"
        return URL(string: "https://\(assetHost)/\(path)")!
    }
    func storedLink(fileID: String, directoryID: String?) async throws -> URL {
        storedDirectoryIDs.append(directoryID)
        return try await storedLink(fileID: fileID)
    }
    func alternateStoredLink(fileID: String) async throws -> URL {
        alternateCalls += 1
        guard fileID == "copied-file" || fileID == "shared-file" else { throw CloudError.invalidResponse }
        switch alternateMode {
        case .same: return try await storedLink(fileID: fileID)
        case .success:
            let path = playbackPath == "/playback-rejected" ? "/playback" : "/copied"
            return URL(string: "https://\(assetHost)\(path)")!
        case .rejected: return URL(string: "https://\(assetHost)/rejected?alternate=1")!
        case .error: throw CloudServiceError.http(503, nil)
        }
    }
    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        refreshCalls += 1
        if delayRefresh { try await Task.sleep(nanoseconds: 300_000_000) }
        guard case .success = refreshMode else { throw CloudError.requestFailed("模拟刷新失败") }
        let cookies = [
            CloudCookie(HTTPCookie(properties: [
                .name: "__pus", .value: "test-auth", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
            ])!),
            CloudCookie(HTTPCookie(properties: [
                .name: "__puus", .value: "session-test", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
            ])!)
        ]
        return CloudAccount(id: "original", name: "Original", cookies: cookies)
    }
    func deleteCopy(fileID: String) async throws {
        deletedIDs.append(fileID)
        cleanupInProgress = true
        defer { cleanupInProgress = false }
        if cleanupHeld { await withCheckedContinuation { cleanupWaiter = $0 } }
        if delayCleanup { try await Task.sleep(nanoseconds: 300_000_000) }
        if failCleanup { throw URLError(.networkConnectionLost) }
    }
}

private struct EmptyShareAccountStorage: CloudAccountStorage {
    func read() throws -> Data? { nil }
    func write(_ data: Data) throws {}
}

@MainActor
private struct ShareFixture {
    let root: URL
    let manager: DownloadManager
    let service: FakeShareService
    let reference: CloudShareReference
    let entry: CloudFileEntry

    init(service: FakeShareService = FakeShareService(), root: URL? = nil,
         provider: CloudProvider = .quark, size: Int64 = 7, name: String = "original.txt") throws {
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        self.service = service
        manager = DownloadManager(stateDirectory: self.root.appendingPathComponent("state"))
        manager.directory = self.root
        manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: [], provider: provider) : nil
        }
        manager.cloudServiceFactory = { account in
            guard account.id == "original" else { throw CloudError.invalidResponse }
            return service
        }
        manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ShareAssetProtocol.self]
            return configuration
        }
        let link = provider == .tianyi ? provider.definition.shareURL(id: "abc123")
            : "https://\(provider.webHost)/s/abc123"
        reference = try CloudShareReference(input: link, passcode: "")
        entry = try JSONDecoder().decode(CloudFileEntry.self, from: JSONSerialization.data(withJSONObject: [
            "fid": "shared-file", "file_name": name, "size": size, "dir": false, "share_fid_token": "token"
        ]))
    }

    func add() throws -> UUID {
        #expect(manager.addShare(reference, entry: entry, directoryID: "0", accountID: "original"))
        return try #require(manager.items.first?.id)
    }

    func wait(_ id: UUID, until predicate: (DownloadItem) -> Bool) async throws -> DownloadItem {
        for _ in 0..<500 {
            if let item = manager.items.first(where: { $0.id == id }), predicate(item) { return item }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let item = manager.items.first { $0.id == id }
        throw CloudError.requestFailed("等待测试任务超时：\(item?.status.label ?? "已移除")，"
            + "\(item?.received ?? 0)/\(item?.expected ?? 0)，共写 \(item?.sharedStorage == true)，\(item?.error ?? "")")
    }
}

@Suite
struct QuarkDownloadTests {
    @Test @MainActor
    func listingHashFollowsTheDownloadedCloudFile() async throws {
        let fixture = try ShareFixture(provider: .aliyun)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDownloadStorageSettings(DownloadStorageSettings(autoClean: false, strictVerify: true))
        var entry = fixture.entry
        entry.contentHashes = [try #require(ContentHash.parse(
            "9a0364b9e99bb480dd25e1f0284c8555", algorithm: .md5))]
        #expect(fixture.manager.addShare(fixture.reference, entry: entry, directoryID: "0", accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        let completed = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        #expect(completed.notice?.contains("严格校验通过") == true)
        #expect(completed.contentHashes == entry.contentHashes)
        #expect(try Data(contentsOf: #require(completed.destination)) == Data("content".utf8))
    }

    @Test @MainActor
    func slowCloudConnectionReconnectsWithoutDiscardingWrittenData() async throws {
        let service = FakeShareService()
        let path = "/scheduler-slow-\(UUID().uuidString)"
        await service.usePoolPath(path)
        let fixture = try ShareFixture(service: service, size: 16 * 1024 * 1024)
        defer {
            SchedulingProtocol.clear(path)
            try? FileManager.default.removeItem(at: fixture.root)
        }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SchedulingProtocol.self]
            return configuration
        }
        let file = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([file], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        for _ in 0..<2_500 {
            let ranges = SchedulingProtocol.snapshot(path).0
            if ranges.contains(where: {
                guard let start = Int($0.dropFirst(6).split(separator: "-").first ?? "") else { return false }
                return start > 0 && start < 1024 * 1024
            }) { break }
            if fixture.manager.items.first(where: { $0.id == id })?.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let ranges = SchedulingProtocol.snapshot(path).0
        #expect(ranges.contains {
            guard let start = Int($0.dropFirst(6).split(separator: "-").first ?? "") else { return false }
            return start > 0 && start < 1024 * 1024
        })
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
        #expect(paused.status == .paused, "\(paused.error ?? "")")
        #expect(paused.received > 0)
        let saved = try SharedParallelStorage.readRanges(item: paused, segments: #require(paused.segments))
        #expect(saved.contains { $0.start == 0 && $0.end > 0 })
        SchedulingProtocol.accelerate(path)
        fixture.manager.resume(id)
        let completed = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        #expect(try Data(contentsOf: #require(completed.destination)) == Data(repeating: 0x5a, count: 16 * 1024 * 1024))
    }

    @Test @MainActor
    func droppedConnectionResumesItsRangeWhileOthersContinue() async throws {
        let service = FakeShareService()
        let path = "/scheduler-slow-drop-\(UUID().uuidString)"
        await service.usePoolPath(path)
        let fixture = try ShareFixture(service: service, size: 16 * 1024 * 1024)
        defer {
            SchedulingProtocol.clear(path)
            try? FileManager.default.removeItem(at: fixture.root)
        }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SchedulingProtocol.self]
            return configuration
        }
        SchedulingProtocol.dropOne(path)
        SchedulingProtocol.setWarm(path)
        let file = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([file], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        for _ in 0..<1_000 {
            if SchedulingProtocol.dropped(path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(SchedulingProtocol.dropped(path))
        SchedulingProtocol.accelerate(path)
        let completed = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        #expect(!(completed.notice ?? "").contains("重试"), "\(completed.notice ?? "")")
        #expect(try Data(contentsOf: #require(completed.destination)) == Data(repeating: 0x5a, count: 16 * 1024 * 1024))
    }

    @Test @MainActor
    func idleSlotTakesOverTailOfSlowRangeWithoutCorruptingFile() async throws {
        let service = FakeShareService()
        let path = "/scheduler-slow-\(UUID().uuidString)"
        await service.usePoolPath(path)
        let fixture = try ShareFixture(service: service, size: 16 * 1024 * 1024)
        defer {
            SchedulingProtocol.clear(path)
            try? FileManager.default.removeItem(at: fixture.root)
        }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SchedulingProtocol.self]
            return configuration
        }
        let file = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([file], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        // Only the first 4 MB range is slow; a request inside its second half proves it was split.
        func tookOverTail() -> Bool {
            SchedulingProtocol.snapshot(path).0.contains {
                let start = Int($0.dropFirst(6).split(separator: "-").first ?? "") ?? 0
                return start > 1024 * 1024 && start < 4 * 1024 * 1024
            }
        }
        for _ in 0..<4_000 {
            if tookOverTail() || fixture.manager.items.first?.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(tookOverTail())
        // The shortened request is still running and now overruns its new end.
        SchedulingProtocol.accelerate(path)
        let completed = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        #expect(completed.received == 16 * 1024 * 1024)
        #expect(try Data(contentsOf: #require(completed.destination)) == Data(repeating: 0x5a, count: 16 * 1024 * 1024))
    }

    @Test(arguments: [4, 128]) @MainActor
    func slowCloudTransferReducesAndRestoresActualConcurrency(connections: Int) async throws {
        let service = FakeShareService()
        let path = "/scheduler-adaptive-\(UUID().uuidString)"
        await service.usePoolPath(path)
        let fixture = try ShareFixture(service: service, size: 200 * 1024 * 1024)
        defer {
            SchedulingProtocol.clear(path)
            try? FileManager.default.removeItem(at: fixture.root)
        }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.setPerformance(DownloadPerformance(connections: connections))
        SchedulingProtocol.setWarm(path)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SchedulingProtocol.self]
            return configuration
        }
        let file = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([file], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        for _ in 0..<500 {
            if SchedulingProtocol.snapshot(path).1 >= connections { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(SchedulingProtocol.snapshot(path).1 >= connections)
        try await Task.sleep(nanoseconds: 8_000_000_000)
        SchedulingProtocol.stallHalf(path)
        for _ in 0..<2_500 {
            if fixture.manager.items.first(where: { $0.id == id })?.notice?
                .contains("并发调整为 \(connections / 2)") == true,
               SchedulingProtocol.snapshot(path).1 <= connections / 2 { break }
            if fixture.manager.items.first(where: { $0.id == id })?.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let reduced = try #require(fixture.manager.items.first(where: { $0.id == id }))
        #expect(reduced.notice?.contains("并发调整为 \(connections / 2)") == true, "\(reduced.error ?? "")")
        #expect(SchedulingProtocol.snapshot(path).1 <= connections / 2)
        var settings = fixture.manager.networkSettings
        settings.maxTotalSpeedBytesPerSecond = 100 * 1024 * 1024
        fixture.manager.setNetworkSettings(settings)
        for _ in 0..<500 {
            if fixture.manager.items.first(where: { $0.id == id })?.notice?
                .contains("恢复并发上限 \(connections)") == true,
               SchedulingProtocol.snapshot(path).1 > connections / 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(fixture.manager.items.first(where: { $0.id == id })?.notice?
            .contains("恢复并发上限 \(connections)") == true)
        #expect(SchedulingProtocol.snapshot(path).1 > connections / 2)
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
        #expect(paused.status == .paused, "\(paused.error ?? "")")
        #expect(paused.received > 0)
    }

    @Test @MainActor
    func cloudTasksWithMaximumConnectionsDoNotBlockEachOther() async throws {
        let service = FakeShareService()
        await service.configure(delaySource: true)
        let fixture = try ShareFixture(service: service, size: 536_870_912)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.setPerformance(DownloadPerformance(tier: .overload, connections: 2_048))
        let first = try fixture.add()
        let second = try fixture.add()
        for _ in 0..<200 {
            if fixture.manager.items.filter({ $0.status == .downloading }).count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(Set(fixture.manager.items.filter { $0.status == .downloading }.map(\.id)) == Set([first, second]))
        fixture.manager.pause(first)
        _ = try await fixture.wait(first) { $0.status == .paused || $0.status == .failed }
        #expect(fixture.manager.items.first(where: { $0.id == second })?.status == .downloading)
        fixture.manager.cancel(second)
        _ = try await fixture.wait(second) { $0.status == .cancelled || $0.status == .failed }
    }

    @Test @MainActor
    func smallCloudFilesRunConcurrently() async throws {
        let service = FakeShareService()
        await service.configure(delaySource: true)
        let fixture = try ShareFixture(service: service, size: 7)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.setPerformance(DownloadPerformance(tier: .overload, connections: 2_048))
        let first = try fixture.add()
        let second = try fixture.add()
        for _ in 0..<200 {
            if fixture.manager.items.filter({ $0.status == .downloading }).count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(fixture.manager.items.filter({ $0.status == .downloading }).count == 2)
        fixture.manager.cancel(first)
        fixture.manager.cancel(second)
        _ = try await fixture.wait(first) { $0.status == .cancelled || $0.status == .failed }
        _ = try await fixture.wait(second) { $0.status == .cancelled || $0.status == .failed }
    }

    @Test @MainActor
    func cloudTasksAreIndependentAcrossAndWithinProviders() async throws {
        let service = FakeShareService()
        await service.configure(delaySource: true)
        let fixture = try ShareFixture(service: service, size: 536_870_912)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.setPerformance(DownloadPerformance(tier: .overload, connections: 1_024))
        var settings = fixture.manager.networkSettings
        settings.simultaneousTasks = 4
        fixture.manager.setNetworkSettings(settings)
        fixture.manager.cloudAccountLookup = { id in
            CloudAccount(id: id, name: "Test", cookies: [], provider: id == "uc" ? .uc : .quark)
        }
        fixture.manager.cloudServiceFactory = { _ in service }
        let first = try fixture.add()
        let second = try fixture.add()
        let third = try fixture.add()
        for _ in 0..<200 {
            if fixture.manager.items.filter({ $0.status == .downloading }).count == 3 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(fixture.manager.items.filter({ $0.status == .downloading }).count == 3)
        let uc = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        #expect(fixture.manager.addShare(uc, entry: fixture.entry, directoryID: "0", accountID: "uc"))
        let ucID = try #require(fixture.manager.items.first?.id)
        for _ in 0..<200 {
            if fixture.manager.items.first(where: { $0.id == ucID })?.status == .downloading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(fixture.manager.items.first(where: { $0.id == ucID })?.status == .downloading)
        #expect(fixture.manager.items.filter({ $0.status == .downloading }).count == 4)
        for id in [first, second, third, ucID] { fixture.manager.cancel(id) }
        for id in [first, second, third, ucID] {
            _ = try await fixture.wait(id) { $0.status == .cancelled || $0.status == .failed }
        }
    }

    @Test @MainActor
    func resolvesDriveAndShareDirectLinksWithFullCookies() async throws {
        let service = FakeShareService()
        await service.usePoolPath("/pool-export-scoped")
        let fixture = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let accountCookie = try #require(HTTPCookie(properties: [
            .name: "login", .value: "account", .domain: ".115.com", .path: "/account"
        ]))
        let oldSession = try #require(HTTPCookie(properties: [
            .name: "session", .value: "old", .domain: ".115.com", .path: "/"
        ]))
        let expiredCookie = try #require(HTTPCookie(properties: [
            .name: "expired", .value: "old", .domain: ".115.com", .path: "/",
            .expires: Date(timeIntervalSince1970: 1)
        ]))
        let account = CloudAccount(id: "original", name: "Original",
                                   cookies: [CloudCookie(accountCookie), CloudCookie(oldSession), CloudCookie(expiredCookie)],
                                   provider: .pan115)
        let file = CloudDownloadCandidate(entry: fixture.entry, directoryID: "nested", subdirectories: ["folder"])
        let drive = try await resolveDirectLinks([file], source: .drive, client: service, account: account)
        #expect(drive.first?.url.query == "link=1")
        #expect(drive.first?.cookie == "login=account; session=link1")
        #expect(await service.storedDirectoryIDs == ["nested"])

        let shareCookie = try #require(HTTPCookie(properties: [
            .name: "share-login", .value: "account", .domain: ".quark.cn", .path: "/account"
        ]))
        let shareAccount = CloudAccount(id: "original", name: "Original",
                                        cookies: [CloudCookie(shareCookie)], provider: .quark)
        let share = try await resolveDirectLinks([file], source: .share(fixture.reference),
                                                 client: service, account: shareAccount)
        #expect(share.first?.file.subdirectories == ["folder"])
        #expect(share.first?.cookie == "session=link1; share-login=account")
        #expect(await service.sourceCalls == 1)
        #expect(await service.directCalls == 1)
        await service.useSourceFileID("wrong-file")
        await #expect(throws: (any Error).self) {
            try await resolveDirectLinks([file], source: .share(fixture.reference), client: service, account: shareAccount)
        }
        await #expect(throws: (any Error).self) {
            try await resolveDirectLinks([file], source: .share(fixture.reference), client: service, account: account)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func verifiedLinkPoolUsesTheSameShareSource(copied: Bool) async throws {
        let service = FakeShareService()
        let marker = UUID().uuidString
        await service.usePoolPath("/pool-\(marker)-share")
        if copied { await service.configure(directFailure: true) }
        let fixture = try ShareFixture(service: service, size: Int64(LinkPoolProtocol.total))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LinkPoolProtocol.self]
            return configuration
        }
        var settings = fixture.manager.networkSettings
        settings.linkPoolEnabled = true
        settings.linkPoolConfirmed = true
        fixture.manager.setNetworkSettings(settings)
        let id = try fixture.add()
        let active = try await fixture.wait(id) { item in
            item.status == .failed || (item.notice?.contains("已启用链接池") == true
                && LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }.count >= 2)
        }
        #expect(active.status == .downloading, "\(active.error ?? "")")
        #expect(await service.sourceCalls == 1)
        if copied {
            #expect(await service.beginCalls == 1)
            #expect(await service.storedCalls == 3)
        } else {
            #expect(await service.directCalls == 3)
            #expect(await service.beginCalls == 0)
        }
        if copied {
            fixture.manager.cancel(id)
            let cancelled = try await fixture.wait(id) { $0.status == .cancelled || $0.status == .failed }
            #expect(cancelled.status == .cancelled, "\(cancelled.error ?? "")")
            #expect(!FileManager.default.fileExists(atPath: cancelled.partialURL.path))
        } else {
            fixture.manager.pause(id)
            let paused = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
            #expect(paused.status == .paused, "\(paused.error ?? "")")
        }
    }

    @Test @MainActor
    func linkPoolRateLimitStopsPrefetchAndSchedulesCooldown() async throws {
        let service = FakeShareService()
        let marker = UUID().uuidString
        await service.usePoolPath("/pool-\(marker)-limited")
        let fixture = try ShareFixture(service: service, size: Int64(LinkPoolProtocol.total))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LinkPoolProtocol.self]
            return configuration
        }
        var settings = fixture.manager.networkSettings
        settings.linkPoolEnabled = true
        settings.linkPoolConfirmed = true
        fixture.manager.setNetworkSettings(settings)
        let candidate = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([candidate], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        let limited = try await fixture.wait(id) { $0.status == .waitingRetry || $0.status == .failed }
        #expect(limited.status == .waitingRetry, "\(limited.error ?? "")")
        #expect(limited.retryNotBefore != nil)
        #expect(await service.storedCalls == 2)
        #expect(LinkPoolProtocol.recorded(for: marker).allSatisfy { $0.1 == "bytes=0-0" })
        fixture.manager.pause(id)
    }

    @Test(.serialized) @MainActor
    func slowLinkPoolSwitchPreservesBufferedRanges() async throws {
        let service = FakeShareService()
        let marker = UUID().uuidString
        await service.usePoolPath("/pool-\(marker)-switch")
        let fixture = try ShareFixture(service: service, size: Int64(LinkPoolProtocol.total))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LinkPoolProtocol.self]
            return configuration
        }
        var settings = fixture.manager.networkSettings
        settings.linkPoolEnabled = true
        settings.linkPoolConfirmed = true
        fixture.manager.setNetworkSettings(settings)
        let candidate = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([candidate], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        for _ in 0..<1_400 {
            let requests = LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }
            if requests.count >= 8 || fixture.manager.items.first?.status == .failed { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let requests = LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }
        #expect(requests.count >= 8, "链接未在持续低速后轮换")
        for index in 0..<4 {
            let segmentStart = index * LinkPoolProtocol.total / 4
            let before = requests.first { $0.1.hasPrefix("bytes=\(segmentStart)-") }
            let after = requests.first { $0.1.hasPrefix("bytes=\(segmentStart + 3 * 1024 * 1024)-") }
            #expect(before != nil && after != nil && before?.0.query != after?.0.query)
        }
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
        #expect(paused.status == .paused, "\(paused.error ?? "")")
        let ranges = try SharedParallelStorage.readRanges(item: paused, segments: #require(paused.segments))
        #expect(ranges.reduce(0) { $0 + $1.end - $1.start } >= 12 * 1024 * 1024)
        let file = try FileHandle(forReadingFrom: paused.partialURL)
        defer { try? file.close() }
        for range in ranges {
            try file.seek(toOffset: UInt64(range.start))
            let result = try file.read(upToCount: Int(range.end - range.start))
            let data = try #require(result)
            #expect(data.count == range.end - range.start)
            #expect(data.allSatisfy { $0 == 0x5a })
        }
        fixture.manager.resume(id)
        let resumed = try await fixture.wait(id) { $0.received > paused.received || $0.status == .failed }
        #expect(resumed.status == .downloading, "\(resumed.error ?? "")")
        #expect(resumed.notice?.contains("链接池未启用") == true)
        #expect(await service.storedCalls == 4)
        fixture.manager.pause(id)
        let pausedAgain = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
        #expect(pausedAgain.status == .paused, "\(pausedAgain.error ?? "")")
    }

    @Test(arguments: CloudProvider.allCases.filter { $0 != .baidu }) @MainActor
    func verifiedLinkPoolUsesDistinctLinksForDriveDownloads(provider: CloudProvider) async throws {
        let service = FakeShareService()
        let marker = UUID().uuidString
        await service.usePoolPath("/pool-\(marker)-\(provider == .pan115 ? "scoped" : "matching")")
        let fixture = try ShareFixture(service: service, size: Int64(LinkPoolProtocol.total))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: [], provider: provider) : nil
        }
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LinkPoolProtocol.self]
            return configuration
        }
        var settings = fixture.manager.networkSettings
        settings.linkPoolEnabled = true
        settings.linkPoolConfirmed = true
        fixture.manager.setNetworkSettings(settings)
        let candidate = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([candidate], accountID: "original", provider: provider))
        let id = try #require(fixture.manager.items.first?.id)
        let active = try await fixture.wait(id) { item in
            item.status == .failed || (item.notice?.contains("已启用链接池") == true
                && LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }.count >= 2)
        }
        #expect(active.status == .downloading, "\(active.error ?? "")")
        #expect(await service.storedCalls == 3)
        let used = Set(LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }.map { $0.0.query })
        #expect(used.count >= 2)
        if provider == .pan115 {
            let requests = LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }
            #expect(requests.allSatisfy {
                guard let query = $0.0.query else { return false }
                return $0.2 == "session=\(query.replacingOccurrences(of: "=", with: ""))"
            })
        }
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
        #expect(paused.status == .paused, "\(paused.error ?? "")")
    }

    @Test(arguments: ["different", "version", "duplicate", "cookie", "unconfirmed"]) @MainActor
    func unverifiedLinkPoolFallsBackToPrimary(mode: String) async throws {
        let service = FakeShareService()
        let marker = UUID().uuidString
        await service.usePoolPath("/pool-\(marker)-\(mode)")
        let fixture = try ShareFixture(service: service, size: Int64(LinkPoolProtocol.total))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDiskMedia(.ssd)
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LinkPoolProtocol.self]
            return configuration
        }
        var settings = fixture.manager.networkSettings
        settings.linkPoolEnabled = true
        settings.linkPoolConfirmed = mode != "unconfirmed"
        fixture.manager.setNetworkSettings(settings)
        let candidate = CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])
        #expect(fixture.manager.addDriveFiles([candidate], accountID: "original"))
        let id = try #require(fixture.manager.items.first?.id)
        let active = try await fixture.wait(id) { item in
            item.status == .failed || (item.sharedStorage == true
                && LinkPoolProtocol.recorded(for: marker).contains { $0.1 != "bytes=0-0" })
        }
        #expect(active.status == .downloading, "\(active.error ?? "")")
        #expect(await service.storedCalls == (mode == "unconfirmed" ? 1 : 3))
        let used = LinkPoolProtocol.recorded(for: marker).filter { $0.1 != "bytes=0-0" }
        #expect(used.allSatisfy { $0.0.query == "link=1" })
        if mode != "unconfirmed" { #expect(active.notice?.contains("链接池未启用") == true) }
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused || $0.status == .failed }
        #expect(paused.status == .paused, "\(paused.error ?? "")")
    }

    @Test @MainActor
    func proxyChangeRecreatesCloudDownloadSession() async throws {
        let fixture = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var sessionsCreated = 0
        fixture.manager.shareSessionConfiguration = {
            sessionsCreated += 1
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ShareAssetProtocol.self]
            return configuration
        }
        let first = try fixture.add()
        let completed = try await fixture.wait(first) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(sessionsCreated == 1)

        var settings = fixture.manager.networkSettings
        settings.followSystemProxy.toggle()
        fixture.manager.setNetworkSettings(settings)
        let second = try fixture.add()
        let next = try await fixture.wait(second) { $0.status == .completed || $0.status == .failed }
        #expect(next.status == .completed)
        #expect(sessionsCreated == 2)
    }

    @Test @MainActor
    func disabledAutoCleanupKeepsCompletedCopyAcrossRestart() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true)
        let fixture = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setDownloadStorageSettings(DownloadStorageSettings(bufferMegabytes: 0, autoClean: false))
        let id = try fixture.add()
        let completed = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(completed.cloudShare?.cleanupAutomatically == false)
        #expect(completed.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.deletedIDs.isEmpty)

        let restored = try ShareFixture(service: service, root: fixture.root)
        restored.manager.setDownloadStorageSettings(DownloadStorageSettings(bufferMegabytes: 0, autoClean: true))
        restored.manager.restoreShareCleanups()
        #expect(!restored.manager.isCleaningCopy(id))
        #expect(await service.deletedIDs.isEmpty)
        restored.manager.retryShareCleanup(id)
        _ = try await restored.wait(id) { $0.cloudShare?.copiedFileID == nil }
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func automaticCleanupDoesNotRemoveSharedCopyMarkedForRetention() async throws {
        let fixture = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        func completed(retain: Bool) -> DownloadItem {
            var item = DownloadItem(id: UUID(), url: URL(string: fixture.reference.url)!,
                                    directory: fixture.root, name: "file", status: .completed)
            item.cloudShare = CloudShareDownloadState(accountID: "original", reference: fixture.reference,
                directoryID: "0", fileID: "source", fileSize: 7, phase: .copied,
                temporaryFolderID: "folder", sharedTemporaryFolder: true, copiedFileID: "copied-file",
                cleanupAutomatically: !retain)
            return item
        }
        let retained = completed(retain: true)
        let cleanable = completed(retain: false)
        try JSONEncoder().encode([retained, cleanable]).write(
            to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: fixture.service, root: fixture.root)
        restored.manager.restoreShareCleanups()
        let waiting = try await restored.wait(cleanable.id) { $0.cloudShare?.cleanupError != nil }
        #expect(waiting.cloudShare?.copiedFileID == "copied-file")
        #expect(await fixture.service.deletedIDs.isEmpty)
    }

    @Test(arguments: [CloudProvider.quark, .uc]) @MainActor
    func sharedTransitCreationIsSerializedAndAccountScoped(provider: CloudProvider) async throws {
        let first = FakeShareService()
        let second = FakeShareService()
        await first.configure(directFailure: true, delayFolder: true)
        await second.configure(directFailure: true, delayFolder: true)
        let fixture = try ShareFixture(service: first, provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.cloudAccountLookup = { id in
            ["original", "second"].contains(id)
                ? CloudAccount(id: id, name: id, cookies: [], provider: provider) : nil
        }
        fixture.manager.cloudServiceFactory = { account in
            if account.id == "original" { return first }
            if account.id == "second" { return second }
            throw CloudError.invalidResponse
        }
        let firstID = try fixture.add()
        let secondID = try fixture.add()
        #expect(fixture.manager.addShare(fixture.reference, entry: fixture.entry, directoryID: "0", accountID: "second"))
        let thirdID = try #require(fixture.manager.items.first?.id)
        for id in [firstID, secondID, thirdID] {
            let item = try await fixture.wait(id) { ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
                || $0.status == .failed }
            #expect(item.status == .completed, "\(item.error ?? "")")
            #expect(item.cloudShare?.sharedTemporaryFolder == true)
            #expect(item.notice?.contains("共享中转目录 Kiki-Transit") == true)
        }
        #expect(await first.folderCalls == 1)
        #expect(await first.folderNames == ["Kiki-Transit"])
        #expect(await first.deletedIDs == ["copied-file"])
        #expect(await second.folderCalls == 1)
        #expect(await second.folderNames == ["Kiki-Transit"])
        #expect(await second.deletedIDs == ["copied-file"])
    }

    @Test(arguments: [CloudProvider.quark, .uc]) @MainActor
    func sharedFolderWaitCanBePaused(provider: CloudProvider) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true)
        await service.holdFolder()
        defer { Task { await service.releaseFolder() } }
        let fixture = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try fixture.add()
        for _ in 0..<200 {
            if await service.folderCalls == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try #require(await service.folderCalls == 1)
        let second = try fixture.add()
        for _ in 0..<200 {
            if await service.sourceCalls == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try #require(await service.sourceCalls == 2)
        fixture.manager.pause(second)
        let paused = try await fixture.wait(second) { $0.status == .paused }
        #expect(paused.cloudShare?.temporaryFolderID == nil)
        await service.releaseFolder()
        let finished = try await fixture.wait(first) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed, "\(finished.error ?? "")")
        #expect(await service.folderCalls == 1)
    }

    @Test(arguments: [CloudProvider.quark, .uc]) @MainActor
    func sharedCopyIsNotRemovedWhileAnotherTaskUsesIt(provider: CloudProvider) async throws {
        let service = FakeShareService()
        let fixture = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        func item(status: DownloadStatus) -> DownloadItem {
            var value = DownloadItem(id: UUID(), url: URL(string: "https://assets.example.test/copied")!,
                                     directory: fixture.root, name: "file", status: status)
            value.cloudShare = CloudShareDownloadState(
                accountID: "original", reference: fixture.reference, directoryID: "0", fileID: "shared-file",
                fileSize: 7, phase: .copied, temporaryFolderID: "temporary-folder",
                sharedTemporaryFolder: true, copiedFileID: "copied-file"
            )
            return value
        }
        let completed = item(status: .completed)
        let paused = item(status: .paused)
        try JSONEncoder().encode([completed, paused]).write(to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: fixture.root, provider: provider)
        restored.manager.retryShareCleanup(completed.id)
        let pending = try await restored.wait(completed.id) { $0.cloudShare?.cleanupError != nil }
        #expect(pending.cloudShare?.cleanupError?.contains("其他任务使用") == true)
        #expect(pending.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test(arguments: [CloudProvider.quark, .uc]) @MainActor
    func sharedTransferWaitsForCopyCleanup(provider: CloudProvider) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true)
        await service.holdCleanup()
        let fixture = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try fixture.add()
        for _ in 0..<200 {
            if await service.cleanupInProgress { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(await service.cleanupInProgress)
        let second = try fixture.add()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await service.beginCalls == 1)
        await service.releaseCleanup()
        for id in [first, second] {
            let result = try await fixture.wait(id) { ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
                || $0.status == .failed }
            #expect(result.status == .completed, "\(result.error ?? "")")
        }
        #expect(await service.beginCalls == 2)
        #expect(await service.beginDuringCleanup == false)
    }

    @Test(arguments: [CloudProvider.quark, .uc]) @MainActor
    func sharedCleanupWaitsForUnresolvedTransferAndRetries(provider: CloudProvider) async throws {
        let service = FakeShareService()
        let fixture = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var completed = DownloadItem(id: UUID(), url: URL(string: "https://assets.example.test/copied")!,
                                     directory: fixture.root, name: "first", status: .completed)
        completed.cloudShare = CloudShareDownloadState(
            accountID: "original", reference: fixture.reference, directoryID: "0", fileID: "source-one",
            fileSize: 7, phase: .copied, temporaryFolderID: "temporary-folder",
            sharedTemporaryFolder: true, copiedFileID: "first-copy"
        )
        var pending = DownloadItem(id: UUID(), url: URL(string: fixture.reference.url)!,
                                   directory: fixture.root, name: "second", status: .paused)
        pending.cloudShare = CloudShareDownloadState(
            accountID: "original", reference: fixture.reference, directoryID: "0", fileID: "source-two",
            fileSize: 7, phase: .transferring, temporaryFolderID: "temporary-folder",
            sharedTemporaryFolder: true, transferTaskID: "transfer-task"
        )
        try JSONEncoder().encode([completed, pending]).write(to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: fixture.root, provider: provider)
        restored.manager.retryShareCleanup(completed.id)
        _ = try await restored.wait(completed.id) { $0.cloudShare?.cleanupError != nil }
        #expect(await service.deletedIDs.isEmpty)
        restored.manager.resume(pending.id)
        _ = try await restored.wait(pending.id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        _ = try await restored.wait(completed.id) { $0.cloudShare?.copiedFileID == nil }
        #expect(Set(await service.deletedIDs) == ["first-copy", "copied-file"])
    }

    @Test(arguments: [CloudProvider.quark, .uc]) @MainActor
    func existingPerTaskTransitDirectoryIsNotReplaced(provider: CloudProvider) async throws {
        let service = FakeShareService()
        let fixture = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var old = DownloadItem(id: UUID(), url: URL(string: fixture.reference.url)!, directory: fixture.root,
                               name: "old.txt", status: .paused)
        old.cloudShare = CloudShareDownloadState(accountID: "original", reference: fixture.reference,
                                                  directoryID: "0", fileID: "shared-file", fileSize: 7,
                                                  phase: .transfer, temporaryFolderID: "temporary-folder")
        try JSONEncoder().encode([old]).write(to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: fixture.root, provider: provider)
        restored.manager.resume(old.id)
        let result = try await restored.wait(old.id) { ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
            || $0.status == .failed }
        #expect(result.status == .completed, "\(result.error ?? "")")
        #expect(result.cloudShare?.sharedTemporaryFolder == nil)
        #expect(await service.folderCalls == 0)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test(arguments: [CloudProvider.quark, .xunlei], [false, true])
    @MainActor
    func cloudPlaybackPrioritizesAndResumesPersistedRanges(provider: CloudProvider, isDrive: Bool) async throws {
        let service = FakeShareService()
        if provider == .quark { await service.configure(assetHost: "dl-pc-zb.drive.quark.cn") }
        await service.usePlaybackPath("/playback")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, provider: provider, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cookies: [CloudCookie]
        let finalFixture: ShareFixture
        if provider == .quark {
            let cookie = try #require(HTTPCookie(properties: [
                .name: "__pus", .value: "test-auth", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
            ]))
            cookies = [CloudCookie(cookie)]
        } else {
            cookies = []
        }
        let account = CloudAccount(id: "original", name: "Original", cookies: cookies, provider: provider)
        fixture.manager.cloudAccountLookup = { $0 == account.id ? account : nil }
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id: UUID
        if isDrive {
            let files = [CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])]
            #expect(fixture.manager.addDriveFiles(files, accountID: "original", provider: provider))
            id = try #require(fixture.manager.items.first?.id)
        } else {
            id = try fixture.add()
        }
        let initial = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        let stream = PlaybackStream(item: initial) { offset in
            DispatchQueue.main.async { fixture.manager.prioritizePlayback(id, offset: offset) }
        }
        let subscription = fixture.manager.$items.sink { items in
            stream.update(items.first { $0.id == id })
        }
        defer { subscription.cancel(); stream.stop() }
        let offset: Int64 = 7_340_123
        let reading = Task.detached {
            var bytes = [UInt8](repeating: 0, count: 128)
            let count = try bytes.withUnsafeMutableBytes {
                try stream.read(at: offset, into: $0.baseAddress!, maximum: $0.count)
            }
            return Array(bytes.prefix(count))
        }
        var available = false
        for _ in 0..<500 {
            if let item = fixture.manager.items.first, item.sharedStorage == true,
               try DownloadPlaybackRanges.read(for: item, at: offset, maximum: 1) != nil {
                available = true
                break
            }
            if fixture.manager.items.first?.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(available, "\(fixture.manager.items.first?.error ?? "")")
        #expect(try await reading.value == (0..<128).map { UInt8((Int(offset) + $0) % 256) })
        #expect(PlaybackCloudProtocol.recordedRanges().contains { $0.hasPrefix("bytes=\(offset)-") })
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused }
        #expect(paused.sharedStorage == true)
        let restored = try ShareFixture(service: service, root: fixture.root, provider: provider,
                                        size: size, name: "video.mp4")
        restored.manager.cloudAccountLookup = { $0 == account.id ? account : nil }
        restored.manager.shareSessionConfiguration = fixture.manager.shareSessionConfiguration
        #expect(restored.manager.items.first?.received == paused.received)
        if provider == .quark {
            await service.usePlaybackPath("/playback-new-link")
            restored.manager.resume(id)
            let switched = try await restored.wait(id) { $0.validator == "\"v2\"" || $0.status == .failed }
            #expect(switched.status != .failed, "\(switched.error ?? "")")
            #expect(switched.checkpointValidator == "\"v1\"")
            #expect(switched.validatorURL?.path == "/playback-new-link")
            restored.manager.pause(id)
            let saved = try await restored.wait(id) { $0.status == .paused }
            #expect(try SharedParallelStorage.readSizes(item: saved, segments: #require(saved.segments)).reduce(0, +)
                    == saved.received)
            finalFixture = try ShareFixture(service: service, root: fixture.root, provider: provider,
                                            size: size, name: "video.mp4")
            finalFixture.manager.cloudAccountLookup = { $0 == account.id ? account : nil }
            finalFixture.manager.shareSessionConfiguration = fixture.manager.shareSessionConfiguration
            #expect(finalFixture.manager.items.first?.received == saved.received)
            #expect(finalFixture.manager.items.first?.checkpointValidator == "\"v1\"")
        } else {
            finalFixture = restored
        }
        finalFixture.manager.resume(id)
        let completed = try await finalFixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        let url = try #require(completed.destination)
        var expected = Data()
        let block = Data((0...255).map(UInt8.init))
        for _ in 0..<65_536 { expected.append(block) }
        #expect(try Data(contentsOf: url) == expected)
        if isDrive { #expect(await service.deletedIDs.isEmpty) }
    }

    @Test(arguments: [false, true])
    @MainActor
    func expiredCloudParallelLinkRefreshesOnce(isDrive: Bool) async throws {
        let service = FakeShareService()
        await service.usePlaybackPath("/playback-expired")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setPerformance(DownloadPerformance(connections: 1))
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id: UUID
        if isDrive {
            let files = [CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])]
            #expect(fixture.manager.addDriveFiles(files, accountID: "original", provider: .quark))
            id = try #require(fixture.manager.items.first?.id)
        } else {
            id = try fixture.add()
        }
        _ = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        await service.usePlaybackPath("/playback-new-link")
        fixture.manager.prioritizePlayback(id, offset: 7_340_123)
        let completed = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        let block = Data((0...255).map(UInt8.init))
        var expected = Data()
        for _ in 0..<65_536 { expected.append(block) }
        #expect(try Data(contentsOf: #require(completed.destination)) == expected)
    }

    @Test(arguments: ["/playback-no-range", "/playback-wrong-range"])
    @MainActor
    func refreshedCloudLinkWithoutValidRangePreservesCheckpoint(path: String) async throws {
        let service = FakeShareService()
        await service.usePlaybackPath(path)
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: URL(string: "https://assets.example.test/playback")!,
                                directory: fixture.root, name: "video.mp4", status: .paused)
        item.received = 3
        item.expected = size
        item.validator = "\"v1\""
        item.validatorURL = item.url
        item.sharedStorage = true
        item.segments = (0..<4).map { index in
            DownloadSegment(start: Int64(index) * size / 4, end: Int64(index + 1) * size / 4 - 1)
        }
        item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: fixture.entry.id,
                                                   fileSize: size, provider: .quark)
        try Data([0, 1, 2]).write(to: item.partialURL)
        try SharedParallelStorage.checkpointPrefix(item: item, segments: #require(item.segments), length: 3)
        try JSONEncoder().encode([item]).write(to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: fixture.root, size: size, name: "video.mp4")
        restored.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        restored.manager.resume(id)
        let failed = try await restored.wait(id) { $0.status == .failed }
        #expect(failed.received == 3)
        #expect(failed.url == item.url)
        #expect(failed.validator == item.validator)
        #expect(try Data(contentsOf: item.partialURL) == Data([0, 1, 2]))
        #expect(try SharedParallelStorage.readSizes(item: failed, segments: #require(failed.segments)).reduce(0, +) == 3)
    }

    @Test
    func cloudResumeProbeCancelsWhileWaitingForHeaders() async throws {
        let jar = try CloudCookieJar(provider: .quark, saved: [],
                                     storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackCloudProtocol.self]
        let probe = CloudResumeProbe(url: URL(string: "https://assets.example.test/playback-delayed-probe")!,
                                     cookies: jar, expected: 16 * 1024 * 1024, configuration: configuration)
        let task = Task { try await probe.run() }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test @MainActor
    func changedShareSourceDoesNotResumeOldSegments() async throws {
        let service = FakeShareService()
        await service.useSourceFileID("different-file")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: URL(string: "https://assets.example.test/playback")!,
                                directory: fixture.root, name: "video.mp4", status: .paused)
        item.received = 3
        item.expected = size
        item.validator = "\"v1\""
        item.validatorURL = item.url
        item.sharedStorage = true
        item.segments = (0..<4).map { index in
            DownloadSegment(start: Int64(index) * size / 4, end: Int64(index + 1) * size / 4 - 1)
        }
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: fixture.reference,
                                                  directoryID: "0", fileID: fixture.entry.id, fileSize: size)
        try Data([0, 1, 2]).write(to: item.partialURL)
        try SharedParallelStorage.checkpointPrefix(item: item, segments: #require(item.segments), length: 3)
        try JSONEncoder().encode([item]).write(to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: fixture.root, size: size, name: "video.mp4")
        restored.manager.resume(id)
        let failed = try await restored.wait(id) { $0.status == .failed }
        #expect(await service.directCalls == 0)
        #expect(failed.received == 3)
        #expect(try Data(contentsOf: item.partialURL) == Data([0, 1, 2]))
        #expect(try SharedParallelStorage.readSizes(item: failed, segments: #require(failed.segments)).reduce(0, +) == 3)
    }

    @Test @MainActor
    func expiredCloudParallelLinkDoesNotRefreshIndefinitely() async throws {
        let service = FakeShareService()
        await service.usePlaybackPath("/playback-expired")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setPerformance(DownloadPerformance(connections: 1))
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        _ = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        fixture.manager.prioritizePlayback(id, offset: 7_340_123)
        let failed = try await fixture.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("刷新后仍不可用") == true)
        #expect(failed.sharedStorage == true)
        #expect(await service.directCalls == 2)
        #expect(FileManager.default.fileExists(atPath: failed.checkpointURL.path))
    }

    @Test
    func cloudPlaybackProbeScopesRedirectCredentials() throws {
        let cookie = try #require(HTTPCookie(properties: [
            .name: "__pus", .value: "test-auth", .domain: ".drive.quark.cn", .path: "/", .secure: "TRUE"
        ]))
        let jar = try CloudCookieJar(provider: .quark, saved: [CloudCookie(cookie)],
                                     storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        let url = try #require(URL(string: "https://dl-pc-zb.drive.quark.cn/video"))
        let probe = CloudPlaybackProbe(url: url, cookies: jar, validator: "\"v1\"", expected: 100,
                                       configuration: .ephemeral) { _ in }
        defer { probe.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        var proposed = URLRequest(url: try #require(URL(string: "https://external.example.test/video")))
        proposed.setValue("private", forHTTPHeaderField: "Cookie")
        proposed.setValue("private", forHTTPHeaderField: "Authorization")
        var result: URLRequest?
        probe.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: proposed) {
            result = $0
        }
        let redirected = try #require(result)
        #expect(redirected.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(redirected.value(forHTTPHeaderField: "Range") == "bytes=0-0")
        #expect(redirected.value(forHTTPHeaderField: "If-Range") == "\"v1\"")
    }

    @Test
    func cloudResumeProbeScopesRedirectCredentials() async throws {
        let cookie = try #require(HTTPCookie(properties: [
            .name: "__pus", .value: "test-auth", .domain: ".drive.quark.cn", .path: "/", .secure: "TRUE"
        ]))
        let jar = try CloudCookieJar(provider: .quark, saved: [CloudCookie(cookie)],
                                     storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackCloudProtocol.self]
        let url = try #require(URL(string: "https://dl-pc-zb.drive.quark.cn/playback-delayed-probe"))
        let probe = CloudResumeProbe(url: url, cookies: jar, expected: 16 * 1024 * 1024,
                                     configuration: configuration)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        var proposed = URLRequest(url: try #require(URL(string: "https://external.example.test/video")))
        proposed.setValue("private", forHTTPHeaderField: "Cookie")
        proposed.setValue("private", forHTTPHeaderField: "Authorization")
        var result: URLRequest?
        probe.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: proposed) {
            result = $0
        }
        let redirected = try #require(result)
        #expect(redirected.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(redirected.value(forHTTPHeaderField: "Range") == "bytes=0-0")
        let running = Task { try await probe.run() }
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
    }

    @Test @MainActor
    func cloudDownloadAutomaticallyUsesVerifiedRanges() async throws {
        let service = FakeShareService()
        await service.usePlaybackPath("/playback")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        let active = try await fixture.wait(id) { ($0.sharedStorage == true && $0.received > 0) || $0.status == .failed }
        #expect(active.status != .failed, "\(active.error ?? "")")
        #expect(active.segments?.count == 4)
        #expect(active.validatorURL?.path == "/playback")
        fixture.manager.pause(id)
        let paused = try await fixture.wait(id) { $0.status == .paused }
        #expect(paused.received > 0)
        fixture.manager.resume(id)
        let finished = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed, "\(finished.error ?? "")")
        let bytes = try Data(contentsOf: #require(finished.destination))
        #expect(bytes.count == size)
        #expect(bytes == PlaybackCloudProtocol.expectedData)
    }

    @Test(arguments: ["/playback-no-range", "/playback-wrong-range"])
    @MainActor
    func cloudAutoProbeFallsBackToSequential(path: String) async throws {
        let service = FakeShareService()
        await service.usePlaybackPath(path)
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        let active = try await fixture.wait(id) { $0.received > 0 || $0.status == .failed }
        #expect(active.status == .downloading, "\(active.error ?? "")")
        #expect(active.segments == nil)
        fixture.manager.pause(id)
        _ = try await fixture.wait(id) { $0.status == .paused }
    }

    @Test(arguments: ["/playback-probe-429", "/playback-rejected"])
    @MainActor
    func cloudAutoParallelPreservesRateLimitAndRejection(path: String) async throws {
        let service = FakeShareService()
        await service.usePlaybackPath(path)
        let fixture = try ShareFixture(service: service, size: 16 * 1024 * 1024, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        let item = try await fixture.wait(id) { $0.status == .waitingRetry || $0.status == .failed }
        if path == "/playback-probe-429" {
            #expect(item.status == .waitingRetry)
            #expect(item.retryNotBefore != nil)
            #expect(item.segments == nil)
            fixture.manager.cancel(id)
            _ = try await fixture.wait(id) { $0.status == .cancelled }
        } else {
            #expect(item.status == .failed)
            #expect(item.error?.contains("未完成文件已保留") == true)
            #expect(item.sharedStorage == true)
            #expect(FileManager.default.fileExists(atPath: item.checkpointURL.path))
        }
    }

    @Test
    func cloudResumeProbeTracks115RedirectLimits() async throws {
        let jar = try CloudCookieJar(provider: .pan115, saved: [],
                                     storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackCloudProtocol.self]
        let url = URL(string: "https://assets.example.test/playback?c=8")!
        let probe = CloudResumeProbe(url: url, cookies: jar, expected: 16 * 1024 * 1024,
                                     configuration: configuration)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let target = URLRequest(url: URL(string: "https://assets.example.test/playback?c=2")!)
        var redirected: URLRequest?
        probe.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: target) {
            redirected = $0
        }
        #expect(redirected != nil)
        #expect(try await probe.run().connectionLimit == 2)
    }

    @Test(arguments: ["/playback-no-range", "/playback-wrong-range", "/playback-probe-429"])
    @MainActor
    func cloudPlaybackKeepsSequentialDownloadWhenRangeIsUnsupported(path: String) async throws {
        let service = FakeShareService()
        await service.usePlaybackPath(path)
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setPerformance(DownloadPerformance(connections: 1))
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        _ = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        fixture.manager.prioritizePlayback(id, offset: size - 100)
        let item = try await fixture.wait(id) { $0.notice?.contains("无法优先下载") == true }
        #expect(item.status == .downloading)
        #expect(item.segments == nil)
        if path == "/playback-probe-429" { #expect(item.retryNotBefore != nil) }
        fixture.manager.pause(id)
        _ = try await fixture.wait(id) { $0.status == .paused }
    }

    @Test @MainActor
    func cloudPlaybackPreservesPartialWhenResourceIdentityChanges() async throws {
        let service = FakeShareService()
        await service.usePlaybackPath("/playback-changed-resource")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setPerformance(DownloadPerformance(connections: 1))
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        let initial = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        fixture.manager.prioritizePlayback(id, offset: size - 100)
        let failed = try await fixture.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("地址已改变") == true)
        #expect(failed.sharedStorage == true)
        #expect(failed.destination == nil)
        #expect(FileManager.default.fileExists(atPath: failed.partialURL.path))
        #expect(try SharedParallelStorage.readSizes(item: failed, segments: #require(failed.segments)).reduce(0, +)
                >= initial.received)
    }

    @Test @MainActor
    func cloudPlaybackPreservesDirectShareAfterRejection() async throws {
        let service = FakeShareService()
        await service.usePlaybackPath("/playback-rejected")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setPerformance(DownloadPerformance(connections: 1))
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        _ = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        fixture.manager.prioritizePlayback(id, offset: size - 100)
        let failed = try await fixture.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.phase == .direct)
        #expect(failed.canResumeFailed)
        #expect(failed.error?.contains("未完成文件已保留") == true)
        #expect(FileManager.default.fileExists(atPath: failed.checkpointURL.path))
        #expect(await service.beginCalls == 0)
    }

    @Test @MainActor
    func cloudPlaybackClosingCancelsPendingProbe() async throws {
        let service = FakeShareService()
        await service.usePlaybackPath("/playback-delayed-probe")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.setPerformance(DownloadPerformance(connections: 1))
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        let id = try fixture.add()
        _ = try await fixture.wait(id) { $0.expected == size && $0.received > 0 }
        fixture.manager.prioritizePlayback(id, offset: size - 100)
        try await Task.sleep(nanoseconds: 100_000_000)
        fixture.manager.cancelPlaybackPriority(id)
        try await Task.sleep(nanoseconds: 700_000_000)
        let item = try #require(fixture.manager.items.first)
        #expect(item.status == .downloading)
        #expect(item.segments == nil)
        fixture.manager.pause(id)
        _ = try await fixture.wait(id) { $0.status == .paused }
    }

    @Test @MainActor
    func newTransferPassesCreatedDirectoryToStoredLink() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true)
        let fixture = try ShareFixture(service: service, provider: .pan115)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = try fixture.add()
        _ = try await fixture.wait(id) { $0.status == .completed }
        #expect(await service.storedDirectoryIDs == ["temporary-folder"])
    }
    @Test @MainActor
    func failedShareRemovalNeedsConfirmationAndPreservesFinishedFiles() async throws {
        let f = try ShareFixture(provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var item = DownloadItem(id: UUID(), url: URL(string: f.reference.url)!,
                                directory: f.root, name: "original.txt", status: .failed)
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
            directoryID: "0", fileID: "shared-file", fileSize: 7, phase: .transfer)
        let finished = f.root.appendingPathComponent(item.name)
        let data = Data("test".utf8)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: f.service, root: f.root, provider: .xunlei)
        for url in [finished, item.partialURL, item.checkpointURL] { try data.write(to: url) }
        restored.manager.removeStoppedTasks([item.id]) { prompt in
            #expect(prompt.failed == 1 && prompt.copies == 0 && prompt.uncertain == 0)
            return .cancel
        }
        #expect(restored.manager.items.first?.status == .failed)
        #expect(try Data(contentsOf: item.partialURL) == data)
        #expect(try Data(contentsOf: item.checkpointURL) == data)
        restored.manager.removeStoppedTasks([item.id]) { _ in .keep }
        #expect(restored.manager.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: item.partialURL.path))
        #expect(!FileManager.default.fileExists(atPath: item.checkpointURL.path))
        #expect(try Data(contentsOf: finished) == data)
        #expect(await f.service.deletedIDs.isEmpty)
        #expect(await f.service.sourceCalls == 0)
        let reloaded = try ShareFixture(root: f.root, provider: .xunlei)
        #expect(reloaded.manager.items.isEmpty)
    }

    @Test @MainActor
    func onlyManualRestartRecoversMissingXunleiCopy() async throws {
        let f = try ShareFixture(provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var item = DownloadItem(id: UUID(), url: URL(string: f.reference.url)!,
                                directory: f.root, name: "original.txt", status: .failed)
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
            directoryID: "0", fileID: "shared-file", fileSize: 7, phase: .copied,
            temporaryFolderID: "old-folder", transferTaskID: "old-transfer", copiedFileID: "missing-copy")
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: f.service, root: f.root, provider: .xunlei)
        restored.manager.resume(item.id)
        let failed = try await restored.wait(item.id) { $0.status == .failed && $0.error != nil }
        #expect(failed.error?.contains("重新下载") == true)
        #expect(failed.cloudShare?.copiedFileID == "missing-copy")
        #expect(await f.service.beginCalls == 0)
        restored.manager.retry(item.id)
        let completed = try await restored.wait(item.id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(completed.cloudShare?.temporaryFolderID == "temporary-folder")
        #expect(await f.service.sourceCalls == 1)
        #expect(await f.service.folderCalls == 1)
        #expect(await f.service.beginCalls == 1)
        #expect(await f.service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func queuedXunleiRestartRetainsRecoveryIntentAcrossRelaunch() async throws {
        let fixture = try ShareFixture(provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var item = DownloadItem(id: UUID(), url: URL(string: fixture.reference.url)!,
                                directory: fixture.root, name: "original.txt", status: .queued)
        item.recoverMissingCopyOnStart = true
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: fixture.reference,
            directoryID: "0", fileID: "shared-file", fileSize: 7, phase: .copied,
            temporaryFolderID: "old-folder", transferTaskID: "old-transfer", copiedFileID: "missing-copy")
        try JSONEncoder().encode([item]).write(to: fixture.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: fixture.service, root: fixture.root, provider: .xunlei)
        #expect(restored.manager.items.first?.status == .paused)
        restored.manager.resume(item.id)
        let completed = try await restored.wait(item.id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(await fixture.service.beginCalls == 1)
    }

    @Test @MainActor
    func cancelledRecordRemovalHandlesMixedBatchWithoutDeletingUnknownCopies() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        func item(_ status: DownloadStatus = .cancelled) -> DownloadItem {
            DownloadItem(id: UUID(), url: URL(string: f.reference.url)!,
                         directory: f.root, name: "file", status: status)
        }
        let ordinary = item()
        let paused = item(.paused)
        var copy = item(.failed)
        copy.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
            directoryID: "0", fileID: "source", fileSize: 7, phase: .copied,
            temporaryFolderID: "folder", copiedFileID: "copied-file")
        var unknown = item(.failed)
        unknown.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
            directoryID: "0", fileID: "source", fileSize: 7, phase: .transferRequested)
        let items = [ordinary, paused, copy, unknown]
        try JSONEncoder().encode(items).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: f.service, root: f.root)
        let manager = restored.manager
        let ids = Set(items.map(\.id))
        var prompts = 0
        manager.removeStoppedTasks(ids) { prompt in
            prompts += 1
            #expect(prompt.count == 3 && prompt.failed == 2 && prompt.copies == 1 && prompt.uncertain == 1)
            return .cancel
        }
        #expect(prompts == 1)
        #expect(manager.items.count == 4)
        #expect(await f.service.deletedIDs.isEmpty)
        manager.removeStoppedTasks(ids) { _ in .delete }
        #expect(manager.items.first { $0.id == unknown.id }?.status == .failed)
        manager.retry(copy.id)
        manager.removeStoppedTasks([copy.id]) { _ in
            Issue.record("正在清理时不应再次移除")
            return .delete
        }
        for _ in 0..<100 {
            if !manager.isCleaningCopy(copy.id) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await f.service.deletedIDs == ["copied-file"])
        #expect(Set(manager.items.map(\.id)) == [paused.id, unknown.id])
        let reloaded = try ShareFixture(root: f.root)
        #expect(Set(reloaded.manager.items.map(\.id)) == [paused.id, unknown.id])
    }

    @Test @MainActor
    func cancelledCleanupFailureRetainsCopyUntilExplicitlyKept() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.service.configure(failCleanup: true)
        var copy = DownloadItem(id: UUID(), url: URL(string: f.reference.url)!,
                                directory: f.root, name: "file", status: .cancelled)
        copy.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
            directoryID: "0", fileID: "source", fileSize: 7, phase: .copied,
            temporaryFolderID: "folder", copiedFileID: "copied-file")
        try JSONEncoder().encode([copy]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: f.service, root: f.root)
        restored.manager.removeStoppedTasks([copy.id]) { _ in .delete }
        let failed = try await restored.wait(copy.id) { $0.cloudShare?.cleanupError != nil }
        #expect(failed.status == .cancelled)
        #expect(failed.cloudShare?.copiedFileID == "copied-file")
        restored.manager.removeStoppedTasks([copy.id]) { prompt in
            #expect(prompt.inspect)
            return .keep
        }
        #expect(restored.manager.items.isEmpty)
        #expect(await f.service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func cancelledDirectTaskRemovesOnlyItsRecordWithoutPrompt() throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let item = DownloadItem(id: UUID(), url: URL(string: "https://example.test/file")!,
                                directory: f.root, name: "file", status: .paused)
        try Data("partial".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(root: f.root)
        restored.manager.cancel(item.id)
        #expect(restored.manager.items.first?.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: item.partialURL.path))
        restored.manager.removeStoppedTasks([item.id]) { _ in
            Issue.record("普通任务无需确认")
            return .cancel
        }
        #expect(restored.manager.items.isEmpty)
    }

    @Test(arguments: [CloudProvider.aliyun, .pikpak, .tianyi]) @MainActor
    func transferOnlyShareStartsWithTransferAndCleansOnlyCopy(provider: CloudProvider) async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let completed = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "无错误信息")")
        #expect(completed.cloud == provider)
        for _ in 0..<100 {
            if await service.deletedIDs == ["copied-file"] { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await service.directCalls == 0)
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func tianyiDownloadUsesRotatedBoundAccountCookies() async throws {
        let service = FakeShareService()
        await service.configure(assetHost: "download.cloud.189.cn")
        let f = try ShareFixture(service: service, provider: .tianyi)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = UUID()
        func account(_ value: String) -> CloudAccount {
            let cookie = HTTPCookie(properties: [.name: "COOKIE_LOGIN_USER", .value: value,
                                                 .domain: ".189.cn", .path: "/", .secure: "TRUE"])!
            return CloudAccount(id: "original", name: "Original", cookies: [CloudCookie(cookie)],
                                provider: .tianyi, tianyiUserID: "user", tianyiSessionID: session)
        }
        var current = account("old")
        f.manager.cloudAccountLookup = { _ in current }
        f.manager.cloudServiceFactory = { _ in
            current = account("rotated")
            return service
        }
        let id = try f.add()
        let completed = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "无错误信息")")
    }

    @Test(arguments: [CloudProvider.aliyun, .pikpak, .tianyi, .quark, .uc]) @MainActor
    func cleanupRequiresInspectionAfterInterruptedOrFailedAttempt(provider: CloudProvider) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, failCleanup: true, delayCleanup: true)
        let f = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        for _ in 0..<100 {
            if await service.deletedIDs.count == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await service.deletedIDs == ["copied-file"])
        let restored = try ShareFixture(service: service, root: f.root, provider: provider)
        restored.manager.restoreShareCleanups()
        let pending = try #require(restored.manager.items.first { $0.id == id })
        #expect(pending.cloudShare?.cleanupRequiresInspection == true)
        #expect(pending.cloudShare?.cleanupError?.contains("检查原账号") == true)
        _ = try await f.wait(id) { $0.cloudShare?.cleanupError != nil }
        #expect(await service.deletedIDs == ["copied-file"])
        await service.configure()
        restored.manager.retryShareCleanup(id)
        _ = try await restored.wait(id) { $0.cloudShare?.copiedFileID == nil }
        #expect(await service.deletedIDs == ["copied-file", "copied-file"])
    }

    @Test @MainActor
    func xunleiShareStartsWithTransferAndCleansOnlyCopy() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let completed = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(completed.cloud == .xunlei)
        for _ in 0..<100 {
            if await service.deletedIDs == ["copied-file"] { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await service.directCalls == 0)
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func ucShareFallsBackToTransferAndCleansOnlyCopy() async throws {
        let service = FakeShareService()
        await service.configure(directForbidden: true)
        let f = try ShareFixture(service: service, provider: .uc)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let completed = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(completed.cloud == .uc)
        for _ in 0..<100 {
            if await service.deletedIDs == ["copied-file"] { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func ucOwnDriveUsesItsBoundProvider() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: .uc)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let files = [CloudDownloadCandidate(entry: f.entry, directoryID: "0", subdirectories: [])]
        #expect(f.manager.addDriveFiles(files, accountID: "original", provider: .uc))
        let id = try #require(f.manager.items.first?.id)
        let result = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(result.cloud == .uc)
        #expect(await service.beginCalls == 0)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func mismatchedAccountProviderCannotStartShareTask() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let reference = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        #expect(f.manager.addShare(reference, entry: f.entry, directoryID: "0", accountID: "original"))
        let id = try #require(f.manager.items.first?.id)
        let result = try await f.wait(id) { $0.status == .failed }
        #expect(result.error?.contains("类型不匹配") == true)
        #expect(await service.sourceCalls == 0)
        #expect(await service.beginCalls == 0)
    }

    @Test @MainActor
    func shareRateLimitRetriesSafeReadWithoutTransferring() async throws {
        let service = FakeShareService()
        await service.configure(sourceRateFailures: 1)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.rateLimitBaseDelay = 0.03
        let id = try f.add()
        let result = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(await service.sourceCalls == 2)
        #expect(await service.beginCalls == 0)
    }

    @Test @MainActor
    func directLinkRateLimitDoesNotTriggerTransfer() async throws {
        let service = FakeShareService()
        await service.configure(directRateFailures: 1)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.rateLimitBaseDelay = 0.03
        let id = try f.add()
        let result = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(await service.beginCalls == 0)
    }

    @Test @MainActor
    func rateLimitedTransferDoesNotRepeatUncertainOperation() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, beginFailure: .throttled)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.rateLimitBaseDelay = 0.15
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.phase == .transferRequested)
        #expect(failed.error?.contains("不确定") == true)
        #expect(failed.retryNotBefore != nil)
        f.manager.confirmShareTransferAbsent(id)
        f.manager.retry(id)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await service.beginCalls == 1)
        #expect(f.manager.items.first { $0.id == id }?.status == .failed)
    }

    @Test @MainActor
    func rateLimitReceivedWhilePausingIsPreserved() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, beginFailure: .throttled, delayBegin: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        _ = try await f.wait(id) { $0.cloudShare?.phase == .transferRequested }
        f.manager.pause(id)
        let paused = try await f.wait(id) { $0.status == .paused }
        #expect(try #require(paused.retryNotBefore).timeIntervalSinceNow > 170)
        #expect(paused.error?.contains("不确定") == true)
        f.manager.resume(id)
        #expect(f.manager.items.first { $0.id == id }?.status == .waitingRetry)
        #expect(await service.beginCalls == 1)
        f.manager.pause(id)
    }

    @Test @MainActor
    func ownDriveDownloadUsesBoundAccountWithoutTransferringOrDeleting() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let files = [CloudDownloadCandidate(entry: f.entry, directoryID: "0", subdirectories: ["Folder"])]
        #expect(f.manager.addDriveFiles(files, accountID: "original"))
        let id = try #require(f.manager.items.first?.id)
        let item = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed)
        #expect(item.cloudShare == nil)
        #expect(item.cloudDrive?.accountID == "original")
        #expect(try String(contentsOf: #require(item.destination), encoding: .utf8) == "content")
        #expect(item.destination?.deletingLastPathComponent().standardizedFileURL
                == f.root.appendingPathComponent("Folder").standardizedFileURL)
        #expect(await service.sourceCalls == 0)
        #expect(await service.beginCalls == 0)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test(arguments: [false, true])
    @MainActor
    func xunleiResumeUsesPreviouslyValidatedURL(share: Bool) async throws {
        let service = FakeShareService()
        await service.configure(failStoredLink: true)
        let f = try ShareFixture(service: service, provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: URL(string: "https://assets.example.test/original")!,
                                directory: f.root, name: "original.txt", status: .paused)
        item.received = 3
        item.expected = 7
        item.validator = "\"v1\""
        item.validatorURL = URL(string: "https://assets.example.test/copied")!
        item.parallelDisabled = true
        if share {
            item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
                directoryID: "0", fileID: f.entry.id, fileSize: 7, phase: .copied,
                temporaryFolderID: "temporary-folder", copiedFileID: "copied-file")
        } else {
            item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: f.entry.id,
                                                       fileSize: 7, provider: .xunlei)
        }
        try Data("con".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root, provider: .xunlei)
        restored.manager.resume(id)
        let result = try await restored.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(try Data(contentsOf: #require(result.destination)) == Data("content".utf8))
        #expect(await service.storedCalls == 0)
    }

    @Test @MainActor
    func xunleiInterruptedTransferRecordsActualResponseURLForResume() async throws {
        let service = FakeShareService()
        await service.configure(slowStored: true)
        let f = try ShareFixture(service: service, provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let interrupted = try await f.wait(id) { $0.status == .failed }
        #expect(interrupted.received == 3)
        #expect(interrupted.validatorURL == URL(string: "https://assets.example.test/slow"))
        await service.configure(failStoredLink: true)
        f.manager.resume(id)
        let result = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(try Data(contentsOf: #require(result.destination)) == Data("content".utf8))
        #expect(await service.storedCalls == 1)
    }

    @Test @MainActor
    func xunleiOldTaskWithoutResponseURLDoesNotReuseUnverifiedLink() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: URL(string: "https://assets.example.test/forbidden")!,
                                directory: f.root, name: "original.txt", status: .paused)
        item.received = 3
        item.expected = 7
        item.validator = "\"v1\""
        item.parallelDisabled = true
        item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: f.entry.id,
                                                   fileSize: 7, provider: .xunlei)
        try Data("bad".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root, provider: .xunlei)
        restored.manager.resume(id)
        let result = try await restored.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(try Data(contentsOf: #require(result.destination)) == Data("content".utf8))
        #expect(await service.storedCalls == 1)
    }

    @Test(arguments: [CloudProvider.pikpak, .tianyi], [false, true])
    @MainActor
    func changedSignedURLDoesNotAppendToOldPartial(provider: CloudProvider, share: Bool) async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: provider)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = UUID()
        let old = URL(string: "https://assets.example.test/copied?old=1")!
        var item = DownloadItem(id: id, url: old, directory: f.root, name: "original.txt", status: .paused)
        item.received = 3
        item.expected = 7
        item.validator = "\"v1\""
        item.validatorURL = old
        item.parallelDisabled = true
        if share {
            item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
                directoryID: "0", fileID: f.entry.id, fileSize: 7, phase: .copied,
                temporaryFolderID: "temporary-folder", copiedFileID: "copied-file")
        } else {
            item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: f.entry.id,
                                                       fileSize: 7, provider: provider)
        }
        try Data("bad".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root, provider: provider)
        restored.manager.resume(id)
        let result = try await restored.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(try Data(contentsOf: #require(result.destination)) == Data("content".utf8))
        #expect(await service.storedCalls == 1)
    }

    @Test(arguments: ["/redirect", "/ignored"])
    @MainActor
    func xunleiResumeDoesNotAppendWhenRedirectedOrRangeIgnored(path: String) async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: URL(string: "https://assets.example.test/original")!,
                                directory: f.root, name: "original.txt", status: .paused)
        item.received = 3
        item.expected = 7
        item.validator = "\"v1\""
        item.validatorURL = URL(string: "https://assets.example.test\(path)")!
        item.parallelDisabled = true
        item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: f.entry.id,
                                                   fileSize: 7, provider: .xunlei)
        try Data("bad".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root, provider: .xunlei)
        restored.manager.resume(id)
        let result = try await restored.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(try Data(contentsOf: #require(result.destination)) == Data("content".utf8))
        #expect(await service.storedCalls == (path == "/redirect" ? 1 : 0))
    }

    @Test(arguments: [false, true])
    @MainActor
    func xunleiExpiredResumeURLFetchesNewLinkSafely(share: Bool) async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service, provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: URL(string: "https://assets.example.test/original")!,
                                directory: f.root, name: "original.txt", status: .paused)
        item.received = 3
        item.expected = 7
        item.validator = "\"v1\""
        item.validatorURL = URL(string: "https://assets.example.test/forbidden")!
        item.parallelDisabled = true
        if share {
            item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
                directoryID: "0", fileID: f.entry.id, fileSize: 7, phase: .copied,
                temporaryFolderID: "temporary-folder", copiedFileID: "copied-file")
        } else {
            item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: f.entry.id,
                                                       fileSize: 7, provider: .xunlei)
        }
        try Data("bad".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root, provider: .xunlei)
        restored.manager.resume(id)
        let result = try await restored.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(try Data(contentsOf: #require(result.destination)) == Data("content".utf8))
        #expect(await service.storedCalls == 1)
    }

    @Test @MainActor
    func ownDriveTaskRestoresAndRetriesWithOriginalAccount() async throws {
        let service = FakeShareService()
        await service.configure(failStoredLink: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.manager.addDriveFiles(
            [CloudDownloadCandidate(entry: f.entry, directoryID: "0", subdirectories: [])],
            accountID: "original"
        ))
        let id = try #require(f.manager.items.first?.id)
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("23018") == true)
        await service.configure()
        let restored = try ShareFixture(service: service, root: f.root)
        restored.manager.retry(id)
        let completed = try await restored.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(await service.beginCalls == 0)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func ownDrive412RefreshesSessionAndNeverDeletesOriginal() async throws {
        let service = FakeShareService()
        await service.configure(assetHost: "dl-pc-zb.drive.quark.cn",
                                needsSession: true, refreshMode: .success)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cookie = CloudCookie(HTTPCookie(properties: [
            .name: "__pus", .value: "test-auth", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!)
        f.manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: [cookie]) : nil
        }
        #expect(f.manager.addDriveFiles(
            [CloudDownloadCandidate(entry: f.entry, directoryID: "0", subdirectories: [])],
            accountID: "original"
        ))
        let id = try #require(f.manager.items.first?.id)
        let completed = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(await service.refreshCalls == 1)
        #expect(await service.alternateCalls == 1)
        #expect(await service.beginCalls == 0)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func ownDriveConnectionRetryKeepsOriginalUntouched() async throws {
        let service = FakeShareService()
        await service.configure(failStoredConnection: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(f.manager.addDriveFiles(
            [CloudDownloadCandidate(entry: f.entry, directoryID: "0", subdirectories: [])],
            accountID: "original"
        ))
        let id = try #require(f.manager.items.first?.id)
        let waiting = try await f.wait(id) { $0.status == .waitingRetry }
        #expect(waiting.cloudDrive?.fileID == f.entry.id)
        await service.configure()
        f.manager.retryNow(id)
        let result = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(result.status == .completed)
        #expect(await service.beginCalls == 0)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func ownDriveTaskFailsIfBoundAccountIsUnavailable() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.cloudAccountLookup = { _ in nil }
        #expect(f.manager.addDriveFiles(
            [CloudDownloadCandidate(entry: f.entry, directoryID: "0", subdirectories: [])],
            accountID: "original"
        ))
        let id = try #require(f.manager.items.first?.id)
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("账号不可用") == true)
        #expect(await f.service.beginCalls == 0)
        #expect(await f.service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func ownDriveTaskNeverRunsShareCleanupEvenWithConflictingState() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var item = DownloadItem(id: UUID(), url: URL(string: "https://pan.quark.cn/")!,
                                directory: f.root, name: "file", status: .completed)
        item.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: "shared-file", fileSize: 7)
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
                                        directoryID: "0", fileID: "shared-file", fileSize: 7,
                                        phase: .copied, copiedFileID: "copied-file")
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root)
        restored.manager.restoreShareCleanups()
        restored.manager.retryShareCleanup(item.id)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func cleanupRejectsMismatchedAccountProvider() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let reference = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        var item = DownloadItem(id: UUID(), url: URL(string: reference.url)!,
                                directory: f.root, name: "file", status: .completed)
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: reference,
                                        directoryID: "0", fileID: "shared-file", fileSize: 7,
                                        phase: .copied, copiedFileID: "copied-file")
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root)
        restored.manager.restoreShareCleanups()
        let result = try await restored.wait(item.id) { $0.cloudShare?.cleanupError != nil }
        #expect(result.cloudShare?.cleanupError?.contains("类型不匹配") == true)
        #expect(result.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func sharePreparationRetriesConnectionWithoutTransferring() async throws {
        let service = FakeShareService()
        await service.configure(sourceFailures: 1)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.retryDelay = 0.02
        let id = try f.add()
        let finished = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed)
        #expect(await service.sourceCalls == 2)
        #expect(await service.beginCalls == 0)
    }

    @Test @MainActor
    func storedCopySurvivesConnectionRetry() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, failStoredConnection: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let waiting = try await f.wait(id) { $0.status == .waitingRetry }
        #expect(waiting.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs.isEmpty)
        await service.configure()
        f.manager.retryNow(id)
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func insufficientDiskSpacePausesBeforeSharePreparationAndResumes() async throws {
        let service = FakeShareService()
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.availableDiskSpace = { _ in 6 }
        let id = try f.add()
        let paused = try await f.wait(id) { $0.status == .paused }
        #expect(paused.error?.contains("磁盘空间不足") == true)
        #expect(await service.sourceCalls == 0)
        #expect(await service.beginCalls == 0)
        f.manager.availableDiskSpace = { _ in 7 }
        f.manager.resume(id)
        let finished = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed)
    }

    @Test @MainActor
    func unavailableDiskCapacityIsReportedButDoesNotBlockDownload() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.availableDiskSpace = { _ in throw CocoaError(.fileReadNoPermission) }
        let id = try f.add()
        let finished = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed)
        #expect(finished.spaceNotice?.contains("无法读取") == true)
    }

    @Test @MainActor
    func diskSpaceCanRunOutAfterTransferWithoutLosingCopy() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var checks = 0
        f.manager.availableDiskSpace = { _ in
            checks += 1
            return checks == 1 ? 7 : 6
        }
        let id = try f.add()
        let paused = try await f.wait(id) { $0.status == .paused }
        #expect(paused.error?.contains("磁盘空间不足") == true)
        #expect(paused.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs.isEmpty)
        f.manager.availableDiskSpace = { _ in 7 }
        f.manager.resume(id)
        let completed = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(completed.status == .completed)
        #expect(await service.beginCalls == 1)
    }

    @Test(arguments: ["dl-pc-zb.drive.quark.cn", "assets.example.test"]) @MainActor
    func storedDownload412ReportsOnlySafeRequestDiagnostics(host: String) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, assetHost: host, rejectStoredDownload: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cookie = CloudCookie(HTTPCookie(properties: [
            .name: "__pus", .value: "test-secret", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!)
        f.manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: [cookie]) : nil
        }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        let error = try #require(failed.error)
        #expect(error.contains("HTTP 412"))
        #expect(error.contains(host == "assets.example.test" ? "其他域名" : "夸克域名"))
        #expect(error.contains(host == "assets.example.test" ? "__pus：无" : "__pus：有"))
        #expect(error.contains("__puus：无"))
        #expect(!error.contains("test-secret"))
        #expect(!error.contains(host))
        #expect(error.contains("副本已保留"))
        #expect(failed.cloudShare?.phase == .copied)
        #expect(await service.beginCalls == 1)
        #expect(await service.alternateCalls == (host == "assets.example.test" ? 1 : 0))
        #expect(await service.refreshCalls == (host == "assets.example.test" ? 0 : 1))
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func missingSessionCookieIsRefreshedBeforeRetryingExistingCopy() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, assetHost: "dl-pc-zb.drive.quark.cn",
                                needsSession: true, refreshMode: .success)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cookie = CloudCookie(HTTPCookie(properties: [
            .name: "__pus", .value: "test-auth", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!)
        f.manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: [cookie]) : nil
        }
        let id = try f.add()
        let item = try await f.wait(id) {
            $0.status == .failed || ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
        }
        #expect(item.status == .completed)
        #expect(await service.refreshCalls == 1)
        #expect(await service.alternateCalls == 1)
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func concurrentDownloadsShareOneSessionRefresh() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, assetHost: "dl-pc-zb.drive.quark.cn",
                                needsSession: true, refreshMode: .success, delayRefresh: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let cookie = CloudCookie(HTTPCookie(properties: [
            .name: "__pus", .value: "test-auth", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!)
        f.manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: [cookie]) : nil
        }
        let first = try f.add()
        let second = try f.add()
        for id in [first, second] {
            let item = try await f.wait(id) {
                $0.status == .failed || ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
            }
            #expect(item.status == .completed)
        }
        #expect(await service.refreshCalls == 1)
        #expect(await service.beginCalls == 2)
    }

    @Test(arguments: [false, true]) @MainActor
    func storedDownload412UsesAlternateLinkWithoutAnotherTransfer(legacyLinkPoolSetting: Bool) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, rejectStoredDownload: true, alternateMode: .success)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var settings = f.manager.networkSettings
        settings.linkPoolEnabled = legacyLinkPoolSetting
        f.manager.setNetworkSettings(settings)
        let id = try f.add()
        let item = try await f.wait(id) {
            $0.status == .failed || ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
        }
        #expect(item.status == .completed)
        #expect(await service.alternateCalls == 1)
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test(arguments: [false, true], [false, true]) @MainActor
    func parallel412UsesAlternateLink(ownDrive: Bool, legacyLinkPoolSetting: Bool) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, alternateMode: .success)
        await service.usePlaybackPath("/playback-rejected")
        let size: Int64 = 16 * 1024 * 1024
        let fixture = try ShareFixture(service: service, size: size, name: "video.mp4")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.manager.shareSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PlaybackCloudProtocol.self]
            return configuration
        }
        var settings = fixture.manager.networkSettings
        settings.linkPoolEnabled = legacyLinkPoolSetting
        fixture.manager.setNetworkSettings(settings)
        let id: UUID
        if ownDrive {
            #expect(fixture.manager.addDriveFiles(
                [CloudDownloadCandidate(entry: fixture.entry, directoryID: "0", subdirectories: [])],
                accountID: "original"
            ))
            id = try #require(fixture.manager.items.first?.id)
        } else {
            id = try fixture.add()
        }
        let finished = try await fixture.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed, "\(finished.error ?? "")")
        #expect(await service.alternateCalls == 1)
        let bytes = try Data(contentsOf: #require(finished.destination))
        #expect(bytes.count == size)
        #expect(bytes == PlaybackCloudProtocol.expectedData)
    }

    @Test(arguments: ["rejected", "error"]) @MainActor
    func failedAlternateLinkIsNotRetriedAndKeepsCopy(mode: String) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, rejectStoredDownload: true,
                                alternateMode: mode == "rejected" ? .rejected : .error)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("HTTP 412") == true)
        #expect(failed.error?.contains("副本已保留") == true)
        #expect(failed.cloudShare?.phase == .copied)
        #expect(await service.alternateCalls == 1)
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs.isEmpty)
    }

    @Test(arguments: ["dl-pc-zb.drive.quark.cn", "assets.example.test"], [false, true]) @MainActor
    func shareDownloadSendsOnlyMatchingAccountCookiesToQuark(host: String, transferred: Bool) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: transferred, assetHost: host)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        func cookie(_ name: String, _ value: String, domain: String, expires: Date? = nil) -> CloudCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"
            ]
            if let expires { properties[.expires] = expires }
            return CloudCookie(HTTPCookie(properties: properties)!)
        }
        let cookies = [
            cookie("__pus", "test-auth", domain: ".quark.cn"),
            cookie("pan-only", "private", domain: "pan.quark.cn"),
            cookie("expired", "private", domain: ".quark.cn", expires: Date(timeIntervalSinceNow: -60))
        ]
        f.manager.cloudAccountLookup = { id in
            id == "original" ? CloudAccount(id: id, name: "Original", cookies: cookies) : nil
        }
        let id = try f.add()
        let item = try await f.wait(id) {
            $0.status == .failed || ($0.status == .completed && $0.cloudShare?.copiedFileID == nil)
        }
        #expect(item.status == .completed)
        #expect(await service.beginCalls == (transferred ? 1 : 0))
    }

    @Test
    func downloadCookiesAreRestrictedByDomainAndTransport() throws {
        let cookie = CloudCookie(HTTPCookie(properties: [
            .name: "__pus", .value: "test-auth", .domain: ".quark.cn", .path: "/", .secure: "TRUE"
        ])!)
        let jar = try CloudCookieJar(account: CloudAccount(id: "test", name: "Test", cookies: [cookie]),
                                     storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        #expect(jar.header(for: try #require(URL(string: "https://dl-pc-zb.drive.quark.cn/file")))?.contains("__pus=test-auth") == true)
        for value in ["https://quark.cn.example.test/file", "https://example.test/file",
                      "http://dl-pc-zb.drive.quark.cn/file", "https://dl-pc-zb.drive.quark.cn:8443/file"] {
            #expect(jar.header(for: try #require(URL(string: value))) == nil)
        }

        var proposed = URLRequest(url: try #require(URL(string: "https://dl-pc-zb.drive.quark.cn/file")))
        proposed.setValue("untrusted", forHTTPHeaderField: "Cookie")
        proposed.setValue("private", forHTTPHeaderField: "Authorization")
        let trusted = try #require(shareRedirectRequest(proposed, cookies: jar))
        #expect(trusted.value(forHTTPHeaderField: "Cookie")?.contains("__pus=test-auth") == true)
        #expect(trusted.value(forHTTPHeaderField: "Authorization") == nil)
        proposed.url = URL(string: "https://example.test/file")
        let external = try #require(shareRedirectRequest(proposed, cookies: jar))
        #expect(external.value(forHTTPHeaderField: "Cookie") == nil)
        proposed.url = URL(string: "http://dl-pc-zb.drive.quark.cn/file")
        #expect(shareRedirectRequest(proposed, cookies: jar) == nil)
    }

    @Test @MainActor
    func redirectedShareDownloadRetainsClientHeadersWithoutCredentials() throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        session.sessionDescription = "quark-share"
        let initialURL = try #require(URL(string: "https://assets.example.test/original"))
        let redirectURL = try #require(URL(string: "https://assets.example.test/redirected"))
        let task = session.dataTask(with: initialURL)
        let response = try #require(HTTPURLResponse(url: initialURL, statusCode: 302,
                                                    httpVersion: nil, headerFields: nil))
        var proposed = URLRequest(url: redirectURL)
        proposed.setValue("private", forHTTPHeaderField: "Cookie")
        proposed.setValue("private", forHTTPHeaderField: "Authorization")
        var redirected: URLRequest?
        f.manager.urlSession(session, task: task, willPerformHTTPRedirection: response,
                             newRequest: proposed) { redirected = $0 }
        let request = try #require(redirected)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == CloudProvider.quark.userAgent)
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://pan.quark.cn/")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!request.httpShouldHandleCookies)
    }

    @Test @MainActor
    func failedStoredLinkReportsStageAndRetryUsesExistingCopy() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, failStoredLink: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("获取转存副本下载链接失败") == true)
        #expect(failed.error?.contains("23018") == true)
        #expect(failed.error?.contains("空间不足") == false)
        #expect(failed.cloudShare?.phase == .copied)
        #expect(failed.cloudShare?.copiedFileID == "copied-file")
        await service.configure()
        f.manager.retry(id)
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func failedCopiedTaskContinuesWithOriginalAccountAndRetainsPartialOnRejection() async throws {
        let service = FakeShareService()
        await service.configure(failStoredLink: true)
        let f = try ShareFixture(service: service, provider: .aliyun)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = UUID()
        var item = DownloadItem(id: id, url: try #require(URL(string: "https://assets.example.test/copied")),
                                directory: f.root, name: "original.txt")
        item.status = .failed
        item.received = 3
        item.expected = 7
        item.validator = "\"v1\""
        item.parallelDisabled = true
        item.cloudShare = CloudShareDownloadState(accountID: "original", reference: f.reference,
                                                  directoryID: "0", fileID: f.entry.id, fileSize: 7,
                                                  phase: .copied, temporaryFolderID: "temporary-folder",
                                                  copiedFileID: "copied-file")
        try Data("con".utf8).write(to: item.partialURL)
        try JSONEncoder().encode([item]).write(to: f.root.appendingPathComponent("state/tasks.json"))
        let restored = try ShareFixture(service: service, root: f.root, provider: .aliyun)
        restored.manager.resume(id)
        let rejected = try await restored.wait(id) { $0.status == .failed }
        #expect(rejected.cloudShare?.copiedFileID == "copied-file")
        #expect(try Data(contentsOf: item.partialURL) == Data("con".utf8))
        #expect(rejected.validator == "\"v1\"")
        await service.configure()
        restored.manager.resume(id)
        let completed = try await restored.wait(id) { $0.status == .completed }
        #expect(try Data(contentsOf: #require(completed.destination)) == Data("content".utf8))
        #expect(await service.beginCalls == 0)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func httpErrorDuringTransferKeepsOutcomeUncertain() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, beginFailure: .http)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.phase == .transferRequested)
        #expect(failed.error?.contains("转存结果不确定") == true)
        #expect(await service.beginCalls == 1)
    }

    @Test @MainActor
    func selectedFilesBecomeTasksInTheirRelativeDirectories() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let second = try JSONDecoder().decode(CloudFileEntry.self, from: Data(
            #"{"fid":"second","file_name":"second.txt","size":7,"dir":false}"#.utf8
        ))
        let files = [
            CloudDownloadCandidate(entry: f.entry, directoryID: "nested",
                                        subdirectories: ["Folder", "Nested"]),
            CloudDownloadCandidate(entry: second, directoryID: "root", subdirectories: [])
        ]
        #expect(f.manager.addShares(f.reference, files: files, accountID: "original"))
        #expect(f.manager.items.count == 2)
        let task = try #require(f.manager.items.first(where: { $0.cloudShare?.fileID == f.entry.id }))
        #expect(task.cloudShare?.directoryID == "nested")
        let finished = try await f.wait(task.id) { $0.status == .completed }
        #expect(finished.destination?.deletingLastPathComponent().standardizedFileURL
                == f.root.appendingPathComponent("Folder/Nested").standardizedFileURL)
        let secondTask = try #require(f.manager.items.first(where: { $0.cloudShare?.fileID == second.id }))
        let secondFinished = try await f.wait(secondTask.id) { $0.status == .completed }
        #expect(secondFinished.destination?.deletingLastPathComponent().standardizedFileURL
                == f.root.standardizedFileURL)
    }

    @Test @MainActor
    func rejectsFolderPathsThroughSymlinks() throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let link = f.root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.root)
        let files = [CloudDownloadCandidate(entry: f.entry, directoryID: "root",
                                                  subdirectories: ["linked"])]
        #expect(!f.manager.addShares(f.reference, files: files, accountID: "original"))
        #expect(f.manager.items.isEmpty)
        #expect(f.manager.inputError != nil)
    }

    @Test @MainActor
    func directSuccessUsesBoundAccountAndNoTransfer() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let accounts = CloudAccounts(storage: EmptyShareAccountStorage())
        try accounts.add(CloudAccount(id: "original", name: "Original", cookies: []))
        try accounts.add(CloudAccount(id: "other", name: "Other", cookies: []))
        try accounts.select("original")
        f.manager.cloudAccountLookup = { id in accounts.accounts.first { $0.id == id } }
        let id = try f.add()
        try accounts.select("other")
        let item = try await f.wait(id) { $0.status == .completed }
        #expect(item.name == "original.txt")
        #expect(try String(contentsOf: #require(item.destination), encoding: .utf8) == "content")
        #expect(await f.service.beginCalls == 0)
        #expect(await f.service.deletedIDs.isEmpty)
    }

    @Test @MainActor
    func retryUsesUpdatedCredentialsForOriginalAccount() async throws {
        let f = try ShareFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let accounts = CloudAccounts(storage: EmptyShareAccountStorage())
        func account(_ credential: String) -> CloudAccount {
            let cookie = HTTPCookie(properties: [
                .name: "__pus", .value: credential, .domain: ".quark.cn", .path: "/", .secure: "TRUE"
            ])!
            return CloudAccount(id: "original", name: "Original", cookies: [CloudCookie(cookie)])
        }
        try accounts.add(account("expired"))
        f.manager.cloudAccountLookup = { id in accounts.accounts.first { $0.id == id } }
        f.manager.cloudServiceFactory = { account in
            guard account.cookies.first?.value == "renewed" else {
                throw CloudError.requestFailed("登录已过期")
            }
            return f.service
        }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("登录已过期") == true)

        try accounts.add(account("renewed"))
        try accounts.add(CloudAccount(id: "other", name: "Other", cookies: []))
        f.manager.retry(id)
        let completed = try await f.wait(id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed)
        #expect(completed.cloudShare?.accountID == "original")
    }

    @Test @MainActor
    func failedDirectDownloadTransfersAndKeepsFailedCleanupAcrossRestart() async throws {
        let service = FakeShareService()
        await service.configure(directForbidden: true, failCleanup: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let item = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.cleanupError != nil }
        #expect(item.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
        f.manager.clearCompleted()
        #expect(f.manager.items.contains { $0.id == id })

        await service.configure()
        let restored = try ShareFixture(service: service, root: f.root)
        restored.manager.restoreShareCleanups()
        #expect(restored.manager.items.first?.cloudShare?.cleanupRequiresInspection == true)
        #expect(await service.deletedIDs == ["copied-file"])
        restored.manager.retryShareCleanup(id)
        _ = try await restored.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.deletedIDs == ["copied-file", "copied-file"])
        restored.manager.clearCompleted()
        #expect(restored.manager.items.isEmpty)
    }

    @Test @MainActor
    func xunleiRedownloadAfterCapacityRejectionUsesSelectedAccountAndFreshFolder() async throws {
        let f = try ShareFixture(provider: .xunlei)
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.service.configure(beginFailure: .capacity)
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.temporaryFolderID != nil)
        let replacement = FakeShareService()
        let accounts = CloudAccounts(storage: EmptyShareAccountStorage())
        try accounts.add(CloudAccount(id: "new", name: "New", cookies: [], provider: .xunlei))
        try accounts.add(CloudAccount(id: "other", name: "Other", cookies: [], provider: .quark))
        f.manager.selectedCloudAccount = { accounts.account(for: $0) }
        f.manager.cloudAccountLookup = { id in accounts.accounts.first { $0.id == id } }
        f.manager.cloudServiceFactory = { account in
            guard account.id == "new" else { throw CloudError.invalidResponse }
            return replacement
        }
        f.manager.retry(id)
        let completed = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(completed.cloudShare?.accountID == "new")
        #expect(await replacement.sourceCalls == 1)
        #expect(await replacement.folderCalls == 1)
        #expect(await replacement.beginCalls == 1)
        #expect(await replacement.deletedIDs == ["copied-file"])
        #expect(await f.service.deletedIDs.isEmpty)
        let restored = try ShareFixture(root: f.root, provider: .xunlei)
        #expect(restored.manager.items.first?.cloudShare?.accountID == "new")
    }

    @Test @MainActor
    func capacityFailureIsShownAndCanBeRetried() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, beginFailure: .capacity)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("空间不足") == true)
        #expect(failed.cloudShare?.phase == .transfer)
        #expect(await service.deletedIDs.isEmpty)
        await service.configure()
        f.manager.retry(id)
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 2)
    }

    @Test @MainActor
    func unknownSaveOutcomeRequiresExplicitConfirmationBeforeRetry() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, beginFailure: .ambiguous)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.retryDelay = 0.01
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.phase == .transferRequested)
        #expect(failed.error?.contains("不确定") == true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await service.beginCalls == 1)
        f.manager.selectedCloudAccount = { CloudAccount(id: "new", name: "New", cookies: [], provider: $0) }
        f.manager.retry(id)
        let blocked = try await f.wait(id) { $0.status == .failed }
        #expect(blocked.cloudShare?.accountID == "original")
        #expect(blocked.cloudShare?.phase == .transferRequested)
        #expect(await service.beginCalls == 1)
        f.manager.selectedCloudAccount = nil
        await service.configure()
        f.manager.confirmShareTransferAbsent(id)
        f.manager.retry(id)
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 2)
    }

    @Test @MainActor
    func savedTransferTaskIsResumedWithoutCreatingAnotherCopy() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, failPoll: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.manager.retryDelay = 0.01
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.phase == .transferring)
        #expect(failed.cloudShare?.transferTaskID == "transfer-task")
        #expect(await service.pollCalls == 3)
        await service.configure()
        let restored = try ShareFixture(service: service, root: f.root)
        restored.manager.retry(id)
        _ = try await restored.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 1)
        #expect(await service.pollCalls == 4)
    }

    @Test @MainActor
    func pauseDuringPreparationCanResume() async throws {
        let service = FakeShareService()
        await service.configure(delaySource: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        try await Task.sleep(nanoseconds: 50_000_000)
        f.manager.pause(id)
        _ = try await f.wait(id) { $0.status == .paused }
        #expect(await service.beginCalls == 0)
        await service.configure()
        f.manager.resume(id)
        _ = try await f.wait(id) { $0.status == .completed }
    }

    @Test @MainActor
    func failedStoredDownloadRetainsCopyForRetry() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, failStored: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.cloudShare?.copiedFileID == "copied-file")
        #expect(await service.deletedIDs.isEmpty)
        await service.configure()
        f.manager.selectedCloudAccount = { CloudAccount(id: "new", name: "New", cookies: [], provider: $0) }
        f.manager.retry(id)
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 1)
        #expect(await service.deletedIDs == ["copied-file"])
    }

    @Test @MainActor
    func pauseDuringSaveRecordsTaskBeforeStopping() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true)
        await service.holdBegin()
        defer { Task { await service.releaseBegin() } }
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        for _ in 0..<100 {
            if await service.beginCalls == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(await service.beginCalls == 1)
        f.manager.pause(id)
        await service.releaseBegin()
        let paused = try await f.wait(id) { $0.status == .paused }
        #expect(paused.cloudShare?.phase == .transferring)
        #expect(paused.cloudShare?.transferTaskID == "transfer-task")
        await service.configure()
        f.manager.resume(id)
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
        #expect(await service.beginCalls == 1)
    }

    @Test @MainActor
    func failedCleanupStateSaveKeepsRecoverableCopyRecord() async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, delayCleanup: true)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        _ = try await f.wait(id) { $0.status == .completed && $0.cloudShare?.copiedFileID != nil }
        let state = f.root.appendingPathComponent("state/tasks.json")
        let backup = f.root.appendingPathComponent("state/tasks-backup.json")
        try FileManager.default.moveItem(at: state, to: backup)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        let item = try await f.wait(id) { $0.cloudShare?.cleanupError != nil }
        #expect(item.cloudShare?.copiedFileID == "copied-file")
        #expect(f.manager.storageError != nil)
        let saved = try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: backup))
        #expect(saved.first?.cloudShare?.copiedFileID == "copied-file")
    }

    @Test(arguments: ["shared-file", "temporary-folder", "0"])
    @MainActor
    func rejectsUnsafeCopyIDs(_ copiedID: String) async throws {
        let service = FakeShareService()
        await service.configure(directFailure: true, returnedCopyID: copiedID)
        let f = try ShareFixture(service: service)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.add()
        let failed = try await f.wait(id) { $0.status == .failed }
        #expect(failed.error?.contains("标识异常") == true)
        #expect(await service.deletedIDs.isEmpty)
    }
}
