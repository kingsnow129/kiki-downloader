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
    private var priorityOffsets: [Int: Int64] = [:]

    init(item: DownloadItem, segments: [DownloadSegment], validator: String,
         configuration: URLSessionConfiguration = .default,
         progress: @escaping (Int64) -> Void, completed: @escaping (ParallelResult) -> Void) {
        self.item = item
        self.segments = segments
        self.validator = validator
        self.progress = progress
        self.completed = completed
        self.sizes = Array(repeating: 0, count: segments.count)
        super.init()
        queue.maxConcurrentOperationCount = 1
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func start() {
        queue.addOperation {
            guard !self.ended else { return }
            do {
                if self.item.sharedStorage == true {
                    let storage = try SharedParallelStorage(item: self.item, segments: self.segments)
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
                for (index, segment) in self.segments.enumerated() {
                    if self.sharedStorage != nil {
                        self.startSharedSegment(index, preferred: nil)
                        continue
                    }
                    let written = self.sizes[index]
                    guard written < segment.end - segment.start + 1 else { continue }
                    let start = segment.start + written
                    var request = URLRequest(url: self.item.url, cachePolicy: .reloadIgnoringLocalCacheData)
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    request.setValue("bytes=\(start)-\(segment.end)", forHTTPHeaderField: "Range")
                    request.setValue(self.validator, forHTTPHeaderField: "If-Range")
                    let task = self.session.dataTask(with: request)
                    self.active[task.taskIdentifier] = SegmentTransfer(
                        task: task, index: index, start: start, end: segment.end, written: written
                    )
                    task.resume()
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
        queue.addOperation {
            guard !self.ended, self.stopping == nil, let storage = self.sharedStorage,
                  let index = self.segments.firstIndex(where: { $0.start <= offset && offset <= $0.end }) else {
                return
            }
            do {
                try storage.flush()
            } catch {
                self.storageFailure = true
                self.stopAll(.failed("保存共写文件失败：\(error.localizedDescription)"))
                return
            }
            guard !storage.ranges.contains(where: { $0.start <= offset && offset < $0.end }) else { return }
            self.priorityOffsets[index] = offset
            if let transfer = self.active.values.first(where: { $0.index == index }) {
                if transfer.start + transfer.written != offset {
                    transfer.reprioritized = true
                    transfer.task.cancel()
                }
            } else {
                self.startSharedSegment(index, preferred: offset)
            }
        }
    }

    private func startSharedSegment(_ index: Int, preferred: Int64?) {
        guard let storage = sharedStorage, stopping == nil,
              !active.values.contains(where: { $0.index == index }) else { return }
        let segment = segments[index]
        var start = preferred ?? segment.start
        if start < segment.start || start > segment.end { start = segment.start }
        for range in storage.ranges {
            if range.start <= start && start < range.end { start = range.end }
        }
        if start > segment.end {
            if preferred != nil { startSharedSegment(index, preferred: nil) }
            return
        }
        let end = min(segment.end, (storage.ranges.first(where: { $0.start > start })?.start ?? (segment.end + 1)) - 1)
        var request = URLRequest(url: item.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue(validator, forHTTPHeaderField: "If-Range")
        let task = session.dataTask(with: request)
        active[task.taskIdentifier] = SegmentTransfer(task: task, index: index, start: start, end: end, written: 0)
        priorityOffsets[index] = nil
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
        for transfer in active.values { transfer.task.cancel() }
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
            if http.statusCode == 200 || http.statusCode == 416 {
                stopAll(.fallback("服务器未接受分片请求，已切换单连接下载。"))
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
                stopAll(.fallback("服务器返回的分片范围无效，已切换单连接下载。"))
                completionHandler(.cancel)
                return
            }
            if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"),
               encoding.lowercased() != "identity" {
                stopAll(.fallback("服务器返回了不支持的内容编码，已切换单连接下载。"))
                completionHandler(.cancel)
                return
            }
            let header = validator.hasPrefix("\"") ? "ETag" : "Last-Modified"
            if http.value(forHTTPHeaderField: header) != validator {
                stopAll(.fallback("服务器未提供匹配的文件校验标识，已切换单连接重新下载。"))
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
        } catch {
            if sharedStorage != nil { storageFailure = true }
            stopAll(.failed(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = active[task.taskIdentifier] else { return }
        do {
            try transfer.file?.synchronize()
            try transfer.file?.close()
        } catch {
            stopping = .failed("保存分片失败：\(error.localizedDescription)")
            for other in active.values where other.task !== task { other.task.cancel() }
        }
        active[task.taskIdentifier] = nil
        if stopping == nil {
            if transfer.reprioritized {
                startSharedSegment(transfer.index, preferred: priorityOffsets[transfer.index])
            } else if let error {
                stopAll(isRetryableConnectionError(error)
                    ? .connectionFailed(error.localizedDescription) : .failed(error.localizedDescription))
            } else if transfer.written != (sharedStorage != nil
                ? transfer.end - transfer.start + 1
                : segments[transfer.index].end - segments[transfer.index].start + 1) {
                stopAll(.failed("分片下载不完整。"))
            } else if sharedStorage != nil {
                startSharedSegment(transfer.index, preferred: priorityOffsets[transfer.index])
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
