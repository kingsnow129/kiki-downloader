import Foundation
import CFNetwork
import Testing
@testable import KikiDownloader

private final class QueuedDownloadMockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var pending: [String: QueuedDownloadMockProtocol] = [:]
    private static var starts: [String: Int] = [:]

    static func startCount(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return starts[key, default: 0]
    }

    static func finish(_ key: String, data: Data = Data("content".utf8)) {
        lock.lock()
        let request = pending.removeValue(forKey: key)
        lock.unlock()
        guard let request, let url = request.request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": "\(data.count)"])!
        request.client?.urlProtocol(request, didReceive: response, cacheStoragePolicy: .notAllowed)
        request.client?.urlProtocol(request, didLoad: data)
        request.client?.urlProtocolDidFinishLoading(request)
    }

    static func clear(_ keys: [String]) {
        lock.lock()
        defer { lock.unlock() }
        for key in keys {
            pending[key] = nil
            starts[key] = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "queue.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let key = request.url?.lastPathComponent else { return }
        Self.lock.lock()
        Self.pending[key] = self
        Self.starts[key, default: 0] += 1
        Self.lock.unlock()
    }

    override func stopLoading() {
        guard let key = request.url?.lastPathComponent else { return }
        Self.lock.lock()
        if Self.pending[key] === self { Self.pending[key] = nil }
        Self.lock.unlock()
    }
}

private final class RetryMockProtocol: URLProtocol {
    enum Mode { case partial, timeout, http, parallel, throttle, retryAfter, parallelThrottle, mixed }
    struct State {
        let mode: Mode
        var ranges: [String] = []
    }
    private static let lock = NSLock()
    private static var states: [String: State] = [:]

    static func register(_ id: String, mode: Mode) {
        lock.lock()
        defer { lock.unlock() }
        states[id] = State(mode: mode)
    }

    static func state(_ id: String) -> State? {
        lock.lock()
        defer { lock.unlock() }
        return states[id]
    }

    static func remove(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        states[id] = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "retry.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let id = url.lastPathComponent
        let range = request.value(forHTTPHeaderField: "Range") ?? ""
        Self.lock.lock()
        guard var state = Self.states[id] else {
            Self.lock.unlock()
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        state.ranges.append(range)
        Self.states[id] = state
        Self.lock.unlock()

        if state.mode == .timeout || (state.mode == .partial && state.ranges.count == 1)
            || (state.mode == .mixed && state.ranges.count != 2)
            || (state.mode == .parallel && range != "bytes=0-0") {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let status: Int
        let headers: [String: String]
        let data: Data
        if state.mode == .throttle || state.mode == .retryAfter && state.ranges.count == 1
            || state.mode == .parallelThrottle && range != "bytes=0-0" || state.mode == .mixed {
            status = 429
            headers = state.mode == .retryAfter ? ["Retry-After": "1", "Content-Length": "0"] : ["Content-Length": "0"]
            data = Data()
        } else if state.mode == .http {
            status = 503
            headers = ["Content-Length": "0"]
            data = Data()
        } else if state.mode == .parallel || state.mode == .parallelThrottle {
            status = 206
            headers = ["Content-Length": "1", "Content-Range": "bytes 0-0/4194304", "ETag": "\"v1\""]
            data = Data([0])
        } else if state.mode == .retryAfter {
            status = 200
            headers = ["Content-Length": "7", "ETag": "\"v1\""]
            data = Data("content".utf8)
        } else {
            status = 206
            headers = ["Content-Length": "4", "Content-Range": "bytes 3-6/7", "ETag": "\"v1\""]
            data = Data("tent".utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct DownloadManagerTests {
    @Test
    func directProxyConfigurationBypassesConfiguredHTTPProxy() async throws {
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        from http.server import BaseHTTPRequestHandler, HTTPServer
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'proxy' if self.path.startswith('http://') else b'direct')
            def log_message(self, format, *args):
                pass
        server = HTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var line = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            line.append(byte)
        }
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port]
        let target = try #require(URL(string: "http://127.0.0.1:\(port)/test"))
        let proxySession = URLSession(configuration: configuration)
        defer { proxySession.invalidateAndCancel() }
        let (body, _) = try await proxySession.data(from: target)
        #expect(body == Data("proxy".utf8))

        NetworkProxy.apply(to: configuration, followSystemProxy: false)
        let directSettings = try #require(configuration.connectionProxyDictionary) as CFDictionary
        for address in ["http://example.test/file", "https://example.test/file"] {
            let url = try #require(URL(string: address))
            let proxies = CFNetworkCopyProxiesForURL(url as CFURL, directSettings).takeRetainedValue() as NSArray
            let proxy = try #require(proxies.firstObject as? NSDictionary)
            #expect(proxy[kCFProxyTypeKey] as? String == kCFProxyTypeNone as String)
        }
        let directSession = URLSession(configuration: configuration)
        defer { directSession.invalidateAndCancel() }
        let (directBody, _) = try await directSession.data(from: target)
        #expect(directBody == Data("direct".utf8))
        NetworkProxy.apply(to: configuration, followSystemProxy: true)
        #expect(configuration.connectionProxyDictionary == nil)
    }

    @Test @MainActor
    func proxyChangeRecreatesSessionWithoutCancellingExistingDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = (0..<3).map { _ in UUID().uuidString }
        defer {
            QueuedDownloadMockProtocol.clear(keys)
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.directory = root
        var sessionsCreated = 0
        manager.downloadSessionConfiguration = {
            sessionsCreated += 1
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        #expect(manager.add("https://queue.example.test/\(keys[0])"))
        let first = try #require(manager.items.first?.id)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[0]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[0]) == 1)
        #expect(sessionsCreated == 1)

        var settings = manager.networkSettings
        settings.followSystemProxy.toggle()
        manager.setNetworkSettings(settings)
        #expect(manager.add("https://queue.example.test/\(keys[1])"))
        let second = try #require(manager.items.first?.id)
        _ = try await waitFor(manager, id: second) { $0.status == .downloading }
        #expect(sessionsCreated == 2)

        settings.simultaneousTasks = 0
        settings.followSystemProxy.toggle()
        manager.setNetworkSettings(settings)
        #expect(manager.performanceError != nil)
        #expect(manager.add("https://queue.example.test/\(keys[2])"))
        let third = try #require(manager.items.first?.id)
        #expect(sessionsCreated == 2)
        for key in keys {
            for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) == 0 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(QueuedDownloadMockProtocol.startCount(key) == 1)
            QueuedDownloadMockProtocol.finish(key)
        }
        for id in [first, second, third] {
            let item = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
            #expect(item.status == .completed)
        }
    }

    @Test @MainActor
    func queuedTasksRestoreAsPaused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = DownloadItem(id: UUID(), url: URL(string: "https://example.test/file")!,
                                directory: root, name: "file", status: .queued)
        try JSONEncoder().encode([item]).write(to: state.appendingPathComponent("tasks.json"))
        let manager = DownloadManager(stateDirectory: state)
        #expect(manager.items.first?.status == .paused)
    }

    @Test @MainActor
    func queuedDownloadsStartWhenSlotsAreReleasedAndCanBePaused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = (0..<3).map { _ in UUID().uuidString }
        defer {
            QueuedDownloadMockProtocol.clear(keys)
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.directory = root
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        var settings = manager.networkSettings
        settings.simultaneousTasks = 1
        manager.setNetworkSettings(settings)
        var ids: [UUID] = []
        for key in keys {
            #expect(manager.add("https://queue.example.test/\(key)"))
            ids.append(try #require(manager.items.first?.id))
        }
        _ = try await waitFor(manager, id: ids[0]) { $0.status == .downloading }
        #expect(manager.items.first { $0.id == ids[1] }?.status == .queued)
        #expect(manager.items.first { $0.id == ids[2] }?.status == .queued)
        manager.pause(ids[2])
        #expect(manager.items.first { $0.id == ids[2] }?.status == .paused)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[0]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[0]) == 1)
        QueuedDownloadMockProtocol.finish(keys[0])
        _ = try await waitFor(manager, id: ids[1]) { $0.status == .downloading }
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[1]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[1]) == 1)
        manager.resume(ids[2])
        #expect(manager.items.first { $0.id == ids[2] }?.status == .queued)
        settings.simultaneousTasks = 2
        manager.setNetworkSettings(settings)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[2]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[2]) == 1)
        QueuedDownloadMockProtocol.finish(keys[1])
        QueuedDownloadMockProtocol.finish(keys[2])
        for id in ids {
            let item = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
            #expect(item.status == .completed)
        }
    }

    @Test @MainActor
    func legacyStrictVerificationDoesNotClaimUnverifiedDownloadSucceeded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = UUID().uuidString
        defer {
            QueuedDownloadMockProtocol.clear([key])
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.directory = root
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        manager.setDownloadStorageSettings(DownloadStorageSettings(bufferMegabytes: 0,
                                                                   autoClean: true,
                                                                   strictVerify: true))
        #expect(manager.add("https://queue.example.test/\(key)"))
        let id = try #require(manager.items.first?.id)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        QueuedDownloadMockProtocol.finish(key)
        let item = try await waitFor(manager, id: id) { $0.status == .paused || $0.status == .failed }
        #expect(item.status == .paused, "\(item.error ?? "")")
        #expect(item.error?.contains("可信来源哈希") == true)
        #expect(item.destination == nil)
        #expect(try Data(contentsOf: item.partialURL) == Data("content".utf8))
        let restored = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        restored.directory = root
        restored.downloadSessionConfiguration = manager.downloadSessionConfiguration
        #expect(restored.downloadStorageSettings.strictVerify)
        var storage = restored.downloadStorageSettings
        storage.strictVerify = false
        restored.setDownloadStorageSettings(storage)
        restored.resume(id)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        QueuedDownloadMockProtocol.finish(key)
        let completed = try await waitFor(restored, id: id) { $0.status == .completed || $0.status == .failed }
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        #expect(try Data(contentsOf: #require(completed.destination)) == Data("content".utf8))
    }

    @Test @MainActor
    func rateLimitAggregatesDownloadsAndCanBeChangedWhileWaiting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = (0..<2).map { _ in UUID().uuidString }
        defer {
            QueuedDownloadMockProtocol.clear(keys)
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.directory = root
        manager.setDiskMedia(.ssd)
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        var settings = manager.networkSettings
        settings.maxTotalSpeedBytesPerSecond = 50_000
        manager.setNetworkSettings(settings)
        let otherManager = DownloadManager(stateDirectory: root.appendingPathComponent("other-state"))
        #expect(otherManager.networkSettings.maxTotalSpeedBytesPerSecond == 0)
        var ids: [UUID] = []
        for key in keys {
            #expect(manager.add("https://queue.example.test/\(key)"))
            ids.append(try #require(manager.items.first?.id))
        }
        for key in keys {
            for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) == 0 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(QueuedDownloadMockProtocol.startCount(key) == 1)
        }
        let data = Data(repeating: 42, count: 60_000)
        let started = ProcessInfo.processInfo.systemUptime
        keys.forEach { QueuedDownloadMockProtocol.finish($0, data: data) }
        for id in ids {
            let item = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
            #expect(item.status == .completed, "\(item.error ?? "")")
            #expect(try Data(contentsOf: #require(item.destination)) == data)
        }
        #expect(ProcessInfo.processInfo.systemUptime - started >= 1.7)

        let key = UUID().uuidString
        defer { QueuedDownloadMockProtocol.clear([key]) }
        settings.maxTotalSpeedBytesPerSecond = 1
        manager.setNetworkSettings(settings)
        #expect(manager.add("https://queue.example.test/\(key)"))
        let id = try #require(manager.items.first?.id)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        QueuedDownloadMockProtocol.finish(key, data: data)
        _ = try await waitFor(manager, id: id) { $0.received > 0 }
        settings.maxTotalSpeedBytesPerSecond = 0
        manager.setNetworkSettings(settings)
        let item = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed, "\(item.error ?? "")")
    }

    @Test(arguments: [false, true]) @MainActor
    func rateLimitedSingleDownloadCanPauseOrCancel(cancel: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = UUID().uuidString
        defer {
            QueuedDownloadMockProtocol.clear([key])
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.directory = root
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        var settings = manager.networkSettings
        settings.maxTotalSpeedBytesPerSecond = 1
        manager.setNetworkSettings(settings)
        #expect(manager.add("https://queue.example.test/\(key)"))
        let id = try #require(manager.items.first?.id)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        QueuedDownloadMockProtocol.finish(key, data: Data(repeating: 1, count: 1_000))
        _ = try await waitFor(manager, id: id) { $0.received > 0 }
        let started = ProcessInfo.processInfo.systemUptime
        if cancel { manager.cancel(id) } else { manager.pause(id) }
        let item = try await waitFor(manager, id: id) {
            $0.status == .paused || $0.status == .cancelled || $0.status == .failed
        }
        #expect(item.status == (cancel ? .cancelled : .paused), "\(item.error ?? "")")
        #expect(ProcessInfo.processInfo.systemUptime - started < 2)
    }

    @Test @MainActor
    func mechanicalDiskTasksWaitForSameDiskAndResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let diskA = root.appendingPathComponent("a")
        let diskB = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: diskA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: diskB, withIntermediateDirectories: true)
        let keys = (0..<3).map { _ in UUID().uuidString }
        defer {
            QueuedDownloadMockProtocol.clear(keys)
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.detectDiskMedia = { directory, _ in
            .init(physicalDisks: [directory.lastPathComponent], isHDD: true)
        }
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        manager.directory = diskA
        #expect(manager.add("https://queue.example.test/\(keys[0])"))
        let first = try #require(manager.items.first?.id)
        #expect(manager.add("https://queue.example.test/\(keys[1])"))
        let second = try #require(manager.items.first?.id)
        manager.directory = diskB
        #expect(manager.add("https://queue.example.test/\(keys[2])"))
        let third = try #require(manager.items.first?.id)
        _ = try await waitFor(manager, id: first) { $0.status == .downloading }
        _ = try await waitFor(manager, id: third) { $0.status == .downloading }
        #expect(manager.items.first { $0.id == second }?.status == .queued)
        #expect(QueuedDownloadMockProtocol.startCount(keys[1]) == 0)
        for key in [keys[0], keys[2]] {
            for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(key) == 0 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(QueuedDownloadMockProtocol.startCount(key) == 1)
        }
        QueuedDownloadMockProtocol.finish(keys[0])
        _ = try await waitFor(manager, id: second) { $0.status == .downloading }
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[1]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        manager.pause(second)
        _ = try await waitFor(manager, id: second) { $0.status == .paused }
        manager.resume(second)
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[1]) < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[1]) == 2)
        QueuedDownloadMockProtocol.finish(keys[1])
        QueuedDownloadMockProtocol.finish(keys[2])
        for id in [first, second, third] {
            let item = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
            #expect(item.status == .completed)
        }
    }

    @Test @MainActor
    func unknownMechanicalDiskBlocksOtherDisksUntilFinished() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = (0..<2).map { _ in UUID().uuidString }
        defer {
            QueuedDownloadMockProtocol.clear(keys)
            try? FileManager.default.removeItem(at: root)
        }
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.detectDiskMedia = { directory, _ in
            directory.lastPathComponent == "unknown"
                ? .init(physicalDisks: nil, isHDD: true)
                : .init(physicalDisks: ["other"], isHDD: false)
        }
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QueuedDownloadMockProtocol.self]
            return configuration
        }
        let unknown = root.appendingPathComponent("unknown")
        try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
        manager.directory = unknown
        #expect(manager.add("https://queue.example.test/\(keys[0])"))
        let first = try #require(manager.items.first?.id)
        manager.directory = root
        #expect(manager.add("https://queue.example.test/\(keys[1])"))
        let second = try #require(manager.items.first?.id)
        _ = try await waitFor(manager, id: first) { $0.status == .downloading }
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[0]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[0]) == 1)
        #expect(manager.items.first { $0.id == second }?.status == .queued)
        #expect(QueuedDownloadMockProtocol.startCount(keys[1]) == 0)
        QueuedDownloadMockProtocol.finish(keys[0])
        _ = try await waitFor(manager, id: second) { $0.status == .downloading }
        for _ in 0..<300 where QueuedDownloadMockProtocol.startCount(keys[1]) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(QueuedDownloadMockProtocol.startCount(keys[1]) == 1)
        QueuedDownloadMockProtocol.finish(keys[1])
        for id in [first, second] {
            let item = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
            #expect(item.status == .completed)
        }
    }

    @MainActor
    private func waitFor(_ manager: DownloadManager, id: UUID,
                         until predicate: (DownloadItem) -> Bool) async throws -> DownloadItem {
        for _ in 0..<300 {
            if let item = manager.items.first(where: { $0.id == id }), predicate(item) { return item }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw CocoaError(.fileReadUnknown)
    }

    @MainActor
    private func retryFixture(_ mode: RetryMockProtocol.Mode) throws -> (DownloadManager, URL, String, UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = UUID().uuidString
        RetryMockProtocol.register(key, mode: mode)
        let state = root.appendingPathComponent("state")
        var partialID: UUID?
        if mode == .partial {
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            var item = DownloadItem(id: UUID(), url: URL(string: "https://retry.example.test/\(key)")!,
                                    directory: root, name: "partial", status: .paused)
            item.validator = "\"v1\""
            item.expected = 7
            try Data("con".utf8).write(to: item.partialURL)
            try JSONEncoder().encode([item]).write(to: state.appendingPathComponent("tasks.json"))
            partialID = item.id
        }
        let manager = DownloadManager(stateDirectory: state)
        manager.directory = root
        manager.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RetryMockProtocol.self]
            return configuration
        }
        if let partialID {
            manager.resume(partialID)
        } else {
            #expect(manager.add("https://retry.example.test/\(key)"))
        }
        return (manager, root, key, try #require(manager.items.first?.id))
    }

    @Test @MainActor
    func connectionRetryPreservesPartialFile() async throws {
        let (manager, root, key, id) = try retryFixture(.partial)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        let waiting = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        #expect(waiting.received == 3)
        #expect(waiting.retryNotice?.contains("1/2") == true)
        manager.retryNow(id)
        let finished = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed)
        #expect(try Data(contentsOf: #require(finished.destination)) == Data("content".utf8))
        #expect(RetryMockProtocol.state(key)?.ranges == ["bytes=3-", "bytes=3-"])
    }

    @Test @MainActor
    func connectionRetryStopsAfterTwoAttemptsAndDoesNotRetryHTTP() async throws {
        let (manager, root, key, id) = try retryFixture(.timeout)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        #expect(manager.retryDelay == 180)
        let first = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        #expect(first.retryNotice?.contains("1/2") == true)
        manager.retryNow(id)
        let second = try await waitFor(manager, id: id) {
            $0.status == .waitingRetry && $0.retryNotice?.contains("2/2") == true
        }
        #expect(second.status == .waitingRetry)
        manager.retryNow(id)
        let failed = try await waitFor(manager, id: id) { $0.status == .failed }
        #expect(failed.error?.contains("连接失败") == true)
        #expect(failed.error?.contains("已自动重试 2 次") == true)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 3)

        let (httpManager, httpRoot, httpKey, httpID) = try retryFixture(.http)
        defer { RetryMockProtocol.remove(httpKey); try? FileManager.default.removeItem(at: httpRoot) }
        let httpFailed = try await waitFor(httpManager, id: httpID) { $0.status == .failed }
        #expect(httpFailed.error?.contains("503") == true)
        #expect(RetryMockProtocol.state(httpKey)?.ranges.count == 1)
    }

    @Test @MainActor
    func retryTimerRunsAutomaticallyAndStopsWhenPaused() async throws {
        let (manager, root, key, id) = try retryFixture(.partial)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        manager.retryDelay = 0.05
        let finished = try await waitFor(manager, id: id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 2)

        let (pausedManager, pausedRoot, pausedKey, pausedID) = try retryFixture(.timeout)
        defer { RetryMockProtocol.remove(pausedKey); try? FileManager.default.removeItem(at: pausedRoot) }
        pausedManager.retryDelay = 0.1
        _ = try await waitFor(pausedManager, id: pausedID) { $0.status == .waitingRetry }
        pausedManager.pause(pausedID)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(RetryMockProtocol.state(pausedKey)?.ranges.count == 1)
        #expect(pausedManager.items[0].status == .paused)
    }

    @Test @MainActor
    func pendingRetryCanBePausedCancelledOrRestored() async throws {
        let (manager, root, key, id) = try retryFixture(.timeout)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        _ = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        #expect(manager.hasActiveTransfers)
        manager.pause(id)
        #expect(manager.items[0].status == .paused)
        #expect(!manager.hasActiveTransfers)
        manager.resume(id)
        _ = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        let restored = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        #expect(restored.items[0].status == .paused)
        #expect(restored.items[0].retryNotice?.contains("重新启动") == true)
        manager.cancel(id)
        #expect(manager.items[0].status == .cancelled)
        #expect(!manager.hasActiveTransfers)
        let calls = RetryMockProtocol.state(key)?.ranges.count
        manager.retryNow(id)
        #expect(RetryMockProtocol.state(key)?.ranges.count == calls)
    }

    @Test @MainActor
    func terminatingPausesWaitingRetries() async throws {
        let (manager, root, key, id) = try retryFixture(.timeout)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        _ = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        var result: String?
        var called = false
        manager.pauseForTermination { error in
            result = error
            called = true
        }
        #expect(called && result == nil)
        #expect(manager.items[0].status == .paused)
        #expect(!manager.hasActiveTransfers)
    }

    @Test @MainActor
    func parallelConnectionFailuresRetryExistingSegments() async throws {
        let (manager, root, key, id) = try retryFixture(.parallel)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        let first = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        #expect(first.segments?.count == 4)
        manager.retryNow(id)
        _ = try await waitFor(manager, id: id) {
            $0.status == .waitingRetry && $0.retryNotice?.contains("2/2") == true
        }
        manager.retryNow(id)
        let failed = try await waitFor(manager, id: id) { $0.status == .failed }
        #expect(failed.segments?.count == 4)
        let ranges = try #require(RetryMockProtocol.state(key)?.ranges)
        #expect(ranges.filter { $0 == "bytes=0-0" }.count == 1)
        #expect(ranges.contains { $0 != "bytes=0-0" })
    }

    @Test @MainActor
    func rateLimitBackoffDoublesAndStopsAfterTwoRetries() async throws {
        let (manager, root, key, id) = try retryFixture(.throttle)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        #expect(manager.rateLimitBaseDelay == 180)
        manager.rateLimitBaseDelay = 0.3
        let first = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        let firstDeadline = try #require(first.retryNotBefore)
        #expect(firstDeadline.timeIntervalSinceNow > 0.15)
        #expect(first.retryNotice?.contains("第 1/2 次自动重试") == true)
        manager.retryNow(id)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 1)
        let second = try await waitFor(manager, id: id) {
            $0.status == .waitingRetry && $0.retryNotice?.contains("第 2/2 次自动重试") == true
        }
        let secondDeadline = try #require(second.retryNotBefore)
        #expect(secondDeadline.timeIntervalSinceNow > 0.4)
        let failed = try await waitFor(manager, id: id) { $0.status == .failed }
        #expect(failed.error?.contains("已自动重试 2 次") == true)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 3)
        manager.retry(id)
        #expect(manager.items[0].status == .failed)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 3)
    }

    @Test @MainActor
    func retryAfterSurvivesPauseAndRestart() async throws {
        let (manager, root, key, id) = try retryFixture(.retryAfter)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        manager.rateLimitBaseDelay = 0.02
        let waiting = try await waitFor(manager, id: id) { $0.status == .waitingRetry }
        #expect(try #require(waiting.retryNotBefore).timeIntervalSinceNow > 0.7)
        manager.retryNow(id)
        manager.pause(id)
        #expect(manager.items[0].status == .paused)
        let restored = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        restored.downloadSessionConfiguration = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RetryMockProtocol.self]
            return configuration
        }
        restored.resume(id)
        #expect(restored.items[0].status == .waitingRetry)
        restored.retryNow(id)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 1)
        let finished = try await waitFor(restored, id: id) { $0.status == .completed || $0.status == .failed }
        #expect(finished.status == .completed)
        #expect(RetryMockProtocol.state(key)?.ranges.count == 2)
    }

    @Test @MainActor
    func parallelRateLimitKeepsSegmentsAndRetryBudgetIsShared() async throws {
        let (parallel, root, key, id) = try retryFixture(.parallelThrottle)
        defer { RetryMockProtocol.remove(key); try? FileManager.default.removeItem(at: root) }
        parallel.rateLimitBaseDelay = 0.03
        let failed = try await waitFor(parallel, id: id) { $0.status == .failed }
        #expect(failed.segments?.count == 4)
        #expect(failed.error?.contains("429") == true)
        #expect(try #require(RetryMockProtocol.state(key)?.ranges).filter { $0 == "bytes=0-0" }.count == 1)

        let (mixed, mixedRoot, mixedKey, mixedID) = try retryFixture(.mixed)
        defer { RetryMockProtocol.remove(mixedKey); try? FileManager.default.removeItem(at: mixedRoot) }
        mixed.retryDelay = 0.03
        mixed.rateLimitBaseDelay = 0.03
        let mixedFailed = try await waitFor(mixed, id: mixedID) { $0.status == .failed }
        #expect(mixedFailed.error?.contains("已自动重试 2 次") == true)
        #expect(RetryMockProtocol.state(mixedKey)?.ranges.count == 3)
    }

    @Test
    func downloadDirectoryPersistsAndRecoversFromCorruptSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let selected = root.appendingPathComponent("downloads", isDirectory: true)

        let manager = DownloadManager(stateDirectory: state)
        try manager.setDirectory(selected)
        #expect(DownloadManager(stateDirectory: state).directory == selected)

        try Data("invalid json".utf8).write(to: state.appendingPathComponent("download-directory.json"))
        let recovered = DownloadManager(stateDirectory: state)
        #expect(recovered.directoryError != nil)
        try recovered.setDirectory(selected)
        #expect(recovered.directoryError == nil)
        #expect(DownloadManager(stateDirectory: state).directory == selected)
    }

    @Test
    func failedDirectorySaveDoesNotChangeSelection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let manager = DownloadManager(stateDirectory: state)
        let original = manager.directory
        try FileManager.default.createDirectory(
            at: state.appendingPathComponent("download-directory.json"),
            withIntermediateDirectories: false
        )

        #expect(throws: (any Error).self) {
            try manager.setDirectory(root.appendingPathComponent("downloads"))
        }
        #expect(manager.directory == original)
    }

    @Test
    func failedClearKeepsCompletedRecordsAndFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("finished.txt")
        try Data("finished".utf8).write(to: destination)
        let completed = DownloadItem(id: UUID(), url: URL(string: "https://example.com/finished.txt")!,
                                     directory: root, name: "finished.txt", status: .completed,
                                     destination: destination)
        let taskFile = state.appendingPathComponent("tasks.json")
        try JSONEncoder().encode([completed]).write(to: taskFile)
        let manager = DownloadManager(stateDirectory: state)
        let backup = state.appendingPathComponent("tasks-backup.json")
        try FileManager.default.moveItem(at: taskFile, to: backup)
        try FileManager.default.createDirectory(at: taskFile, withIntermediateDirectories: false)

        manager.clearCompleted()

        #expect(manager.items.map(\.id) == [completed.id])
        #expect(manager.storageError?.contains("任务记录未更改") == true)
        #expect(try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: backup)).map(\.id) == [completed.id])
        #expect(try String(contentsOf: destination, encoding: .utf8) == "finished")
    }

    @Test @MainActor
    func downloadsAndRejectsHTTPError() async throws {
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import time
        from http.server import BaseHTTPRequestHandler, HTTPServer
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path in ('/ok', '/ok2', '/slow', '/unknown'):
                    if self.path == '/slow':
                        time.sleep(0.25)
                    self.send_response(200)
                    if self.path != '/unknown':
                        self.send_header('Content-Length', '7')
                    self.end_headers()
                    self.wfile.write(b'content')
                else:
                    self.send_response(404)
                    self.end_headers()
                    self.wfile.write(b'not found')
            def log_message(self, format, *args):
                pass
        server = HTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var line = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            line.append(byte)
        }
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = DownloadManager(stateDirectory: directory.appendingPathComponent("state"))
        manager.directory = directory
        #expect(manager.add("http://127.0.0.1:\(port)/ok"))
        #expect(manager.add("http://127.0.0.1:\(port)/ok2"))
        #expect(manager.add("http://127.0.0.1:\(port)/missing"))

        for _ in 0..<100 {
            if manager.items.allSatisfy({ $0.status == .completed || $0.status == .failed }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let successes = manager.items.filter { ["ok", "ok2"].contains($0.url.lastPathComponent) }
        let failure = try #require(manager.items.first { $0.url.lastPathComponent == "missing" })
        #expect(successes.count == 2)
        #expect(successes.allSatisfy { $0.status == .completed })
        let destinations = try successes.map { try #require($0.destination) }
        #expect(failure.status == .failed)
        #expect(failure.error?.contains("404") == true)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("missing").path))

        #expect(manager.add("http://127.0.0.1:\(port)/slow"))
        let active = try #require(manager.items.first { $0.url.lastPathComponent == "slow" })
        _ = try await waitFor(manager, id: active.id) { $0.status == .downloading }
        manager.clearCompleted()
        #expect(Set(manager.items.map(\.id)) == Set([failure.id, active.id]))
        #expect(manager.items.first { $0.id == active.id }?.status == .downloading)
        let taskFile = directory.appendingPathComponent("state/tasks.json")
        let saved = try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: taskFile))
        #expect(Set(saved.map(\.id)) == Set([failure.id, active.id]))
        for destination in destinations {
            #expect(try String(contentsOf: destination, encoding: .utf8) == "content")
        }

        for _ in 0..<100 {
            if manager.items.first(where: { $0.id == active.id })?.status == .completed { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(manager.items.first { $0.id == active.id }?.status == .completed)

        manager.availableDiskSpace = { _ in 6 }
        #expect(manager.add("http://127.0.0.1:\(port)/ok"))
        let limitedID = try #require(manager.items.first?.id)
        for _ in 0..<100 {
            if manager.items.first(where: { $0.id == limitedID })?.status == .paused { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let limited = try #require(manager.items.first { $0.id == limitedID })
        #expect(limited.status == .paused)
        #expect(limited.error?.contains("磁盘空间不足") == true)
        #expect(!FileManager.default.fileExists(atPath: limited.partialURL.path))
        manager.availableDiskSpace = { _ in 7 }
        manager.resume(limitedID)
        for _ in 0..<100 {
            if manager.items.first(where: { $0.id == limitedID })?.status == .completed { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(manager.items.first { $0.id == limitedID }?.status == .completed)

        #expect(manager.add("http://127.0.0.1:\(port)/unknown"))
        let unknownID = try #require(manager.items.first?.id)
        for _ in 0..<100 {
            if manager.items.first(where: { $0.id == unknownID })?.status == .completed { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let unknown = try #require(manager.items.first { $0.id == unknownID })
        #expect(unknown.status == .completed)
        #expect(unknown.spaceNotice?.contains("文件大小未知") == true)
        let restored = DownloadManager(stateDirectory: directory.appendingPathComponent("state"))
        #expect(Set(restored.items.map(\.id)) == Set([failure.id, active.id, limitedID, unknownID]))
    }
}
