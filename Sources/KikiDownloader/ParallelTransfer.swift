import Foundation

struct DownloadSegment: Codable, Equatable {
    let start: Int64
    let end: Int64
}

enum ParallelResult {
    case completed
    case paused
    case cancelled
    case fallback(String)
    case failed(String)
    case connectionFailed(String)
    case rateLimited(RateLimitError)
    case cloudCachedLinkExpired
    case cloudLinkExpired
    case cloudRejected(String, URL?, Bool)
    case cloudRemoteFailure(String)
}

func isRetryableConnectionError(_ error: Error) -> Bool {
    let error = error as NSError
    guard error.domain == NSURLErrorDomain else { return false }
    return [URLError.timedOut.rawValue, URLError.cannotFindHost.rawValue,
            URLError.cannotConnectToHost.rawValue, URLError.networkConnectionLost.rawValue,
            URLError.notConnectedToInternet.rawValue, URLError.dnsLookupFailed.rawValue].contains(error.code)
}

private final class SegmentTransfer {
    let task: URLSessionDataTask
    let index: Int
    let start: Int64
    let end: Int64
    var written: Int64
    var lastSync: Int64
    var file: FileHandle?
    var reprioritized = false
    var pendingRateCallbacks = 0
    var deferredCompletion: (URLSession, URLSessionTask, Error?)?

    init(task: URLSessionDataTask, index: Int, start: Int64, end: Int64, written: Int64) {
        self.task = task
        self.index = index
        self.start = start
        self.end = end
        self.written = written
        self.lastSync = written
    }
}

final class ParallelTransfer: NSObject, URLSessionDataDelegate {
    private let item: DownloadItem
    private let segments: [DownloadSegment]
    private let validator: String
    private let cloudCookies: CloudCookieJar?
    private let requestURL: URL
    private let usedCachedLink: Bool
    private let usedAlternateLink: Bool
    private let connectionLimit: Int
    private let bufferBudget: WriteBufferBudget?
    private let rateLimiter: GlobalDownloadRateLimiter
    private let bufferMegabytes: Int
    private let progress: (Int64) -> Void
    private let completed: (ParallelResult) -> Void
    private let queue = OperationQueue()
    private var session: URLSession!
    private var active: [Int: SegmentTransfer] = [:]
    private var sizes: [Int64]
    private var stopping: ParallelResult?
    private var ended = false
    private var lastUpdate = Date.distantPast
    private var sharedStorage: SharedParallelStorage?
    private var storageFailure = false
    private var flushTimer: DispatchSourceTimer?
    private var playbackWindow: StoredRange?
    private var probeWindow: StoredRange?
    private var playbackScheduling = false

    init(item: DownloadItem, segments: [DownloadSegment], validator: String,
         configuration: URLSessionConfiguration = .default,
         cloudCookies: CloudCookieJar? = nil, requestURL: URL? = nil, usedCachedLink: Bool = false,
         usedAlternateLink: Bool = false, connectionLimit: Int = 4,
         bufferBudget: WriteBufferBudget? = nil, rateLimiter: GlobalDownloadRateLimiter,
         bufferMegabytes: Int = 0,
         progress: @escaping (Int64) -> Void, completed: @escaping (ParallelResult) -> Void) {
        self.item = item
        self.segments = segments
        self.validator = validator
        self.cloudCookies = cloudCookies
        self.requestURL = requestURL ?? item.url
        self.usedCachedLink = usedCachedLink
        self.usedAlternateLink = usedAlternateLink
        self.connectionLimit = connectionLimit
        self.bufferBudget = bufferBudget
        self.rateLimiter = rateLimiter
        self.bufferMegabytes = bufferMegabytes
        self.progress = progress
        self.completed = completed
        self.sizes = Array(repeating: 0, count: segments.count)
        super.init()
        queue.maxConcurrentOperationCount = 1
        configuration.httpMaximumConnectionsPerHost = connectionLimit
        if cloudCookies != nil {
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
        }
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func start() {
        queue.addOperation {
            guard !self.ended else { return }
            do {
                if self.item.sharedStorage == true {
                    let storage = try SharedParallelStorage(item: self.item, segments: self.segments,
                                                            budget: self.bufferBudget,
                                                            bufferMegabytes: self.bufferMegabytes)
                    self.sharedStorage = storage
                    self.sizes = storage.sizes
                    self.startFlushTimer()
                } else {
                    for (index, segment) in self.segments.enumerated() {
                        let url = self.item.segmentURL(index)
                        if FileManager.default.fileExists(atPath: url.path) {
                            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                            guard let size = attributes[.size] as? NSNumber else {
                                throw ParallelError.invalidFile
                            }
                            self.sizes[index] = size.int64Value
                        }
                        guard self.sizes[index] >= 0,
                              self.sizes[index] <= segment.end - segment.start + 1 else {
                            throw ParallelError.invalidFile
                        }
                    }
                }
                self.notifyProgress()
                if self.sharedStorage != nil {
                    if self.connectionLimit == 4 {
                        for index in self.segments.indices {
                            try self.startSharedSegment(index)
                        }
                    } else {
                        self.playbackScheduling = true
                        try self.startPlaybackSegments()
                    }
                } else {
                    try self.startLegacySegments()
                }
                if self.active.isEmpty { self.finish(.completed) }
            } catch {
                self.finish(.failed(error.localizedDescription))
            }
        }
    }

    func pause() { requestStop(.paused) }
    func cancel() { requestStop(.cancelled) }

    func prioritize(offset: Int64) {
        prioritize(offset: offset, end: nil)
    }

    func prioritizeProbe(offset: Int64, end: Int64) {
        prioritize(offset: offset, end: end)
    }

    func clearPlaybackPriority() {
        queue.addOperation {
            self.playbackWindow = nil
            self.probeWindow = nil
        }
    }

    private func prioritize(offset: Int64, end: Int64?) {
        queue.addOperation {
            guard !self.ended, self.stopping == nil, let storage = self.sharedStorage,
                  offset >= 0, offset < self.item.expected else {
                return
            }
            do {
                try storage.flush()
            } catch {
                self.storageFailure = true
                self.stopAll(.failed("保存共写文件失败：\(error.localizedDescription)"))
                return
            }
            let limit = min(self.item.expected, offset + min(self.item.expected - offset, 8_388_608))
            let requestedEnd = end.map { min(limit, max(offset + 1, min($0, self.item.expected - 1) + 1)) } ?? limit
            let requested = StoredRange(start: offset, end: requestedEnd)
            let existing = end == nil ? self.playbackWindow : self.probeWindow
            if end == nil { self.playbackWindow = requested } else { self.probeWindow = requested }
            var missing = offset
            for range in storage.ranges where range.start <= missing && range.end > missing {
                missing = range.end
            }
            guard missing < requested.end else { return }
            let covering = self.active.values.first {
                $0.start <= missing && missing <= $0.end && !$0.reprioritized
            }
            if !self.playbackScheduling {
                self.playbackScheduling = true
                for transfer in self.active.values {
                    transfer.reprioritized = true
                    transfer.task.cancel()
                }
            } else if let covering, covering.start + covering.written < missing {
                covering.reprioritized = true
                covering.task.cancel()
            } else if covering == nil && !(existing.map { $0.start <= missing && missing < $0.end } ?? false),
                      let transfer = self.active.values.first(where: {
                          !$0.reprioritized && !self.overlaps($0, requested)
                      }) {
                transfer.reprioritized = true
                transfer.task.cancel()
            } else {
                do {
                    try self.startPlaybackSegments()
                } catch {
                    self.stopAll(.failed(error.localizedDescription))
                }
            }
        }
    }

    private func overlaps(_ transfer: SegmentTransfer, _ range: StoredRange) -> Bool {
        transfer.start < range.end && range.start <= transfer.end
    }

    private func startPlaybackSegments() throws {
        guard let storage = sharedStorage, stopping == nil else { return }
        while active.count < connectionLimit {
            let reserved = storage.ranges + active.values.map { StoredRange(start: $0.start, end: $0.end + 1) }
            let chunkSize: Int64
            if playbackWindow != nil || probeWindow != nil {
                chunkSize = 1_048_576
            } else if connectionLimit > 4 {
                let count = Int64(connectionLimit)
                chunkSize = max(262_144, item.expected / count + (item.expected % count == 0 ? 0 : 1))
            } else {
                chunkSize = item.expected
            }
            let windows = [probeWindow, playbackWindow].compactMap { $0 }
                + [StoredRange(start: 0, end: item.expected)]
            var selected: (Int, Int64, Int64)?
            for window in windows {
                var cursor = window.start
                for range in reserved.sorted(by: { $0.start < $1.start }) {
                    if range.end <= cursor { continue }
                    if range.start > cursor { break }
                    cursor = max(cursor, range.end)
                }

                guard cursor < window.end,
                      let index = segments.firstIndex(where: { $0.start <= cursor && cursor <= $0.end }) else {
                    continue
                }
                let nextReserved = reserved.filter { $0.start > cursor }.map(\.start).min() ?? item.expected
                let end = min(window.end, min(segments[index].end + 1,
                                             min(nextReserved, cursor + min(chunkSize, item.expected - cursor))))
                if end > cursor { selected = (index, cursor, end - 1); break }
            }
            guard let (index, start, end) = selected else { return }
            let task = session.dataTask(with: try request(start: start, end: end))
            active[task.taskIdentifier] = SegmentTransfer(task: task, index: index, start: start, end: end, written: 0)
            task.resume()
        }
    }

    private func startLegacySegments() throws {
        guard stopping == nil else { return }
        for (index, segment) in segments.enumerated() where active.count < connectionLimit {
            guard !active.values.contains(where: { $0.index == index }) else { continue }
            let written = sizes[index]
            guard written < segment.end - segment.start + 1 else { continue }
            let start = segment.start + written
            let task = session.dataTask(with: try request(start: start, end: segment.end))
            active[task.taskIdentifier] = SegmentTransfer(
                task: task, index: index, start: start, end: segment.end, written: written
            )
            task.resume()
        }
    }

    private func request(start: Int64, end: Int64) throws -> URLRequest {
        var request = URLRequest(url: requestURL, cachePolicy: .reloadIgnoringLocalCacheData)
        if let cloudCookies {
            guard let safe = shareRedirectRequest(request, cookies: cloudCookies) else {
                throw ParallelError.invalidResponse
            }
            request = safe
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue(validator, forHTTPHeaderField: "If-Range")
        return request
    }

    private func startSharedSegment(_ index: Int) throws {
        guard let storage = sharedStorage, stopping == nil,
              !active.values.contains(where: { $0.index == index }) else { return }
        let segment = segments[index]
        var start = segment.start
        for range in storage.ranges {
            if range.start <= start && start < range.end { start = range.end }
        }
        guard start <= segment.end else { return }
        let end = min(segment.end, (storage.ranges.first(where: { $0.start > start })?.start ?? (segment.end + 1)) - 1)
        let request = try request(start: start, end: end)
        let task = session.dataTask(with: request)
        active[task.taskIdentifier] = SegmentTransfer(task: task, index: index, start: start, end: end, written: 0)
        task.resume()
    }

    private func requestStop(_ reason: ParallelResult) {
        queue.addOperation {
            self.stopAll(reason)
        }
    }

    private func stopAll(_ reason: ParallelResult) {
        guard !ended else { return }
        if case .failed = reason {
            stopping = reason
        } else if stopping == nil {
            stopping = reason
        }
        for transfer in active.values {
            transfer.task.cancel()
            rateLimiter.cancel(transfer.task)
        }
        if active.isEmpty { finish(stopping ?? reason) }
    }

    private func finish(_ result: ParallelResult) {
        guard !ended else { return }
        ended = true
        flushTimer?.cancel()
        flushTimer = nil
        var finalResult = result
        if let storage = sharedStorage {
            do {
                try storage.close(flushPending: !storageFailure)
            } catch {
                finalResult = .failed("保存共写文件失败：\(error.localizedDescription)")
            }
            sharedStorage = nil
        }
        session.finishTasksAndInvalidate()
        DispatchQueue.main.async { self.completed(finalResult) }
    }

    private func startFlushTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.queue.addOperation { [weak self] in
                guard let self, !self.ended, !self.storageFailure else { return }
                do {
                    try self.sharedStorage?.flush()
                } catch {
                    self.storageFailure = true
                    self.stopAll(.failed("保存共写文件失败：\(error.localizedDescription)"))
                }
            }
        }
        flushTimer = timer
        timer.resume()
    }

    private func notifyProgress() {
        let total = sizes.reduce(0, +)
        DispatchQueue.main.async { self.progress(total) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let cloudCookies else { completionHandler(request); return }
        guard !usedCachedLink, let transfer = active[task.taskIdentifier],
              var safe = shareRedirectRequest(request, cookies: cloudCookies) else {
            completionHandler(nil)
            return
        }
        do {
            let limit = try effectiveConnectionLimit(connectionLimit, provider: cloudCookies.provider,
                                                     urls: [response.url, request.url].compactMap { $0 })
            guard limit == connectionLimit else {
                stopAll(.failed("115 重定向地址的并发限制已降低，请重试任务。"))
                completionHandler(nil)
                return
            }
        } catch {
            stopAll(.failed(error.localizedDescription))
            completionHandler(nil)
            return
        }
        safe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        safe.setValue("bytes=\(transfer.start)-\(transfer.end)", forHTTPHeaderField: "Range")
        safe.setValue(validator, forHTTPHeaderField: "If-Range")
        completionHandler(safe)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = active[dataTask.taskIdentifier] else {
            completionHandler(.cancel)
            return
        }
        let request = dataTask.currentRequest
        Task { @MainActor in
            ResponseDiagnostics.shared.record(request: request, response: response, body: nil, download: true)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 429 {
            let limited = RateLimitError.from(http)
            if case .rateLimited(let previous) = stopping {
                let retryAfter = [previous.retryAfter, limited.retryAfter].compactMap { $0 }.max()
                stopping = .rateLimited(RateLimitError(retryAfter: retryAfter, message: previous.message))
            } else if case .paused = stopping {
                stopping = .rateLimited(limited)
            } else if stopping == nil {
                stopAll(.rateLimited(limited))
            }
            completionHandler(.cancel)
            return
        }
        guard stopping == nil else {
            completionHandler(.cancel)
            return
        }
        do {
            guard let http = response as? HTTPURLResponse else { throw ParallelError.invalidResponse }
            if cloudCookies != nil, usedCachedLink,
               (300...399).contains(http.statusCode) || [401, 403, 404, 410].contains(http.statusCode) {
                stopAll(.cloudCachedLinkExpired)
                completionHandler(.cancel)
                return
            }
            if cloudCookies != nil, [401, 403, 410].contains(http.statusCode) {
                stopAll(.cloudLinkExpired)
                completionHandler(.cancel)
                return
            }
            if cloudCookies != nil, let expectedURL = item.validatorURL, let responseURL = http.url {
                guard expectedURL == responseURL else {
                    stopAll(.failed("网盘下载地址已改变，无法确认分片身份；已保留未完成文件。"))
                    completionHandler(.cancel)
                    return
                }
            } else if cloudCookies != nil {
                throw ParallelError.invalidResponse
            }
            if let cloudCookies, http.statusCode == 412 {
                let request = dataTask.currentRequest
                let url = http.url
                let refreshURL: URL? = request.flatMap { request in
                    guard let url, requestCookieNames(request).contains("__pus"),
                          !requestCookieNames(request).contains("__puus"),
                          cloudCookies.cookies(for: url).contains(where: { $0.name == "__pus" }) else { return nil }
                    return url
                }
                let message = shareDownload412Message(responseURL: url, request: request, provider: cloudCookies.provider)
                stopAll(.cloudRejected(message, refreshURL, usedAlternateLink))
                completionHandler(.cancel)
                return
            }
            if cloudCookies != nil, !(200...299).contains(http.statusCode), http.statusCode != 416 {
                stopAll(.cloudRemoteFailure(ParallelError.http(http.statusCode).localizedDescription))
                completionHandler(.cancel)
                return
            }
            if http.statusCode == 200 || http.statusCode == 416 {
                stopAll(.fallback("服务器未接受分片请求。"))
                completionHandler(.cancel)
                return
            }
            guard http.statusCode == 206 else { throw ParallelError.http(http.statusCode) }
            guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let parsed = DownloadResponsePlan.parseContentRange(range),
                  parsed.start == transfer.start, parsed.end == transfer.end,
                  parsed.total == item.expected,
                  http.expectedContentLength < 0 ||
                    http.expectedContentLength == transfer.end - transfer.start + 1 else {
                stopAll(.fallback("服务器返回的分片范围无效。"))
                completionHandler(.cancel)
                return
            }
            if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"),
               encoding.lowercased() != "identity" {
                stopAll(.fallback("服务器返回了不支持的内容编码。"))
                completionHandler(.cancel)
                return
            }
            let header = validator.hasPrefix("\"") ? "ETag" : "Last-Modified"
            if http.value(forHTTPHeaderField: header) != validator {
                stopAll(.fallback("服务器未提供匹配的文件校验标识。"))
                completionHandler(.cancel)
                return
            }
            if sharedStorage != nil {
                completionHandler(.allow)
                return
            }
            let url = item.segmentURL(transfer.index)
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw ParallelError.createFile
                }
            }
            let file = try FileHandle(forWritingTo: url)
            transfer.file = file
            guard try file.seekToEnd() == UInt64(transfer.written) else {
                throw ParallelError.invalidFile
            }
            completionHandler(.allow)
        } catch {
            stopAll(.failed(error.localizedDescription))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = active[dataTask.taskIdentifier], stopping == nil else { return }
        do {
            let remaining = sharedStorage != nil
                ? transfer.end - transfer.start + 1 - transfer.written
                : segments[transfer.index].end - segments[transfer.index].start + 1 - transfer.written
            guard Int64(data.count) <= remaining else {
                throw ParallelError.invalidFile
            }
            if let storage = sharedStorage {
                try storage.append(data, atOffset: transfer.start + transfer.written, segment: transfer.index)
            } else {
                guard let file = transfer.file else { throw ParallelError.invalidFile }
                try file.write(contentsOf: data)
                if transfer.written + Int64(data.count) - transfer.lastSync >= 1_048_576 {
                    try file.synchronize()
                    transfer.lastSync = transfer.written + Int64(data.count)
                }
            }
            transfer.written += Int64(data.count)
            sizes = sharedStorage?.sizes ?? sizes
            if sharedStorage == nil { sizes[transfer.index] = transfer.written }
            if Date().timeIntervalSince(lastUpdate) >= 0.2 {
                lastUpdate = Date()
                notifyProgress()
            }
            guard !rateLimiter.consumeIfAvailable(data.count) else { return }
            dataTask.suspend()
            transfer.pendingRateCallbacks += 1
            rateLimiter.wait(for: dataTask, bytes: data.count) { [weak self, weak transfer] allowed in
                self?.queue.addOperation {
                    guard let self, let transfer else { return }
                    transfer.pendingRateCallbacks -= 1
                    if allowed, dataTask.state == .suspended { dataTask.resume() }
                    if transfer.pendingRateCallbacks == 0, let deferred = transfer.deferredCompletion {
                        transfer.deferredCompletion = nil
                        self.urlSession(deferred.0, task: deferred.1, didCompleteWithError: deferred.2)
                    }
                }
            }
        } catch {
            if sharedStorage != nil { storageFailure = true }
            stopAll(.failed(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = active[task.taskIdentifier] else { return }
        if transfer.pendingRateCallbacks > 0 {
            transfer.deferredCompletion = (session, task, error)
            if error != nil { rateLimiter.cancel(task) }
            return
        }
        do {
            try transfer.file?.synchronize()
            try transfer.file?.close()
        } catch {
            stopping = .failed("保存分片失败：\(error.localizedDescription)")
            for other in active.values where other.task !== task { other.task.cancel() }
        }
        active[task.taskIdentifier] = nil
        if stopping == nil {
            do {
                if transfer.reprioritized {
                    if playbackScheduling { try startPlaybackSegments() }
                    else { try startSharedSegment(transfer.index) }
                } else if let error {
                    stopAll(isRetryableConnectionError(error)
                        ? .connectionFailed(error.localizedDescription) : .failed(error.localizedDescription))
                } else if transfer.written != (sharedStorage != nil
                    ? transfer.end - transfer.start + 1
                    : segments[transfer.index].end - segments[transfer.index].start + 1) {
                    stopAll(.failed("分片下载不完整。"))
                } else if sharedStorage != nil {
                    if playbackScheduling { try startPlaybackSegments() }
                    else { try startSharedSegment(transfer.index) }
                } else {
                    try startLegacySegments()
                }
            } catch {
                stopAll(.failed(error.localizedDescription))
            }
        }
        notifyProgress()
        if active.isEmpty { finish(stopping ?? .completed) }
    }
}

private enum ParallelError: LocalizedError {
    case invalidFile, invalidResponse, createFile, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidFile: return "分片文件无效，无法继续下载。"
        case .invalidResponse: return "服务器未返回有效的 HTTP 响应。"
        case .createFile: return "无法创建分片文件，请检查保存目录权限。"
        case .http(let code): return "服务器返回 HTTP \(code)，分片下载失败。"
        }
    }
}
