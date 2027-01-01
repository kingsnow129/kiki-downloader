import Foundation

enum IntegrityVerificationResult {
    case hashMatched, sampleMatched(Int, Int), mismatch, sampleUnavailable
}

private final class CloudIntegritySampleRequest: NSObject, URLSessionDataDelegate {
    private let url: URL
    private let finalURL: URL
    private let cookies: CloudCookieJar
    private let validator: String
    private let expected: Int64
    private let range: ClosedRange<Int64>
    private let queue = OperationQueue()
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var completion: ((Result<Data, Error>) -> Void)?
    private var cancelled = false
    private var finished = false
    private var body = Data()

    init(url: URL, finalURL: URL, cookies: CloudCookieJar, validator: String, expected: Int64,
         range: ClosedRange<Int64>, configuration: URLSessionConfiguration) {
        self.url = url
        self.finalURL = finalURL
        self.cookies = cookies
        self.validator = validator
        self.expected = expected
        self.range = range
        super.init()
        queue.maxConcurrentOperationCount = 1
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 12
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func run() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    self.completion = { continuation.resume(with: $0) }
                    guard !self.cancelled else {
                        self.finish(.failure(CancellationError()))
                        return
                    }
                    let request = URLRequest(url: self.url, cachePolicy: .reloadIgnoringLocalCacheData)
                    guard let safe = self.prepare(request) else {
                        self.finish(.failure(CloudIntegritySampleError.unavailable))
                        return
                    }
                    let task = self.session.dataTask(with: safe)
                    self.task = task
                    task.resume()
                }
            }
        } onCancel: {
            self.queue.addOperation {
                self.cancelled = true
                if self.completion != nil { self.finish(.failure(CancellationError())) }
            }
        }
    }

    private func prepare(_ request: URLRequest) -> URLRequest? {
        guard var safe = shareRedirectRequest(request, cookies: cookies) else { return nil }
        safe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        safe.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        safe.setValue(validator, forHTTPHeaderField: "If-Range")
        return safe
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(prepare(request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let length = range.upperBound - range.lowerBound + 1
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              let actual = http.value(forHTTPHeaderField: "Content-Range").flatMap(DownloadResponsePlan.parseContentRange),
              actual.start == range.lowerBound, actual.end == range.upperBound, actual.total == expected,
              http.expectedContentLength < 0 || http.expectedContentLength == length,
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
              http.value(forHTTPHeaderField: validator.hasPrefix("\"") ? "ETag" : "Last-Modified") == validator,
              http.url == finalURL else {
            completionHandler(.cancel)
            finish(.failure(CloudIntegritySampleError.unavailable))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let length = range.upperBound - range.lowerBound + 1
        guard Int64(body.count) + Int64(data.count) <= length else {
            finish(.failure(CloudIntegritySampleError.unavailable))
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        } else if Int64(body.count) == range.upperBound - range.lowerBound + 1 {
            finish(.success(body))
        } else {
            finish(.failure(CloudIntegritySampleError.unavailable))
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        guard !finished, let completion else { return }
        finished = true
        self.completion = nil
        task?.cancel()
        session.invalidateAndCancel()
        completion(result)
    }
}

private enum CloudIntegritySampleError: Error { case unavailable }

func sampleCloudIntegrity(file: URL, url: URL, finalURL: URL, cookies: CloudCookieJar,
                          validator: String, expected: Int64,
                          configurations: [URLSessionConfiguration]) async throws -> IntegrityVerificationResult {
    guard expected > 0 else { return .sampleUnavailable }
    let head = min(1_048_576, max(1, expected / 4))
    let middle = min(524_288, max(1, expected / 8))
    let starts = [Int64(0), max(0, expected / 3 - middle / 2),
                  max(0, (expected / 3) * 2 - middle / 2), max(0, expected - head)]
    let lengths = [head, middle, middle, head]
    var ranges: [ClosedRange<Int64>] = []
    for (start, length) in zip(starts, lengths) {
        let adjusted = max(start, (ranges.last?.upperBound ?? -1) + 1)
        let end = min(expected - 1, start + length - 1)
        if adjusted <= end { ranges.append(adjusted...end) }
    }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    guard try handle.seekToEnd() == UInt64(expected) else { throw CocoaError(.fileReadCorruptFile) }
    var samples: [Data] = []
    for range in ranges {
        try Task.checkCancellation()
        try handle.seek(toOffset: UInt64(range.lowerBound))
        let length = Int(range.upperBound - range.lowerBound + 1)
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw CocoaError(.fileReadCorruptFile)
        }
        samples.append(data)
    }
    guard configurations.count >= ranges.count else { return .sampleUnavailable }
    return try await withThrowingTaskGroup(of: Bool?.self) { group in
        for index in ranges.indices {
            let request = CloudIntegritySampleRequest(url: url, finalURL: finalURL, cookies: cookies,
                                                       validator: validator, expected: expected,
                                                       range: ranges[index], configuration: configurations[index])
            let local = samples[index]
            group.addTask {
                do {
                    return try await request.run() == local
                } catch {
                    try Task.checkCancellation()
                    let failure = error as NSError
                    NSLog("远端抽样不可用（%@，%ld）。", failure.domain, failure.code)
                    return nil
                }
            }
        }
        var matched = 0
        for try await result in group {
            if result == false {
                group.cancelAll()
                return .mismatch
            }
            if result == true { matched += 1 }
        }
        return matched == 0 ? .sampleUnavailable : .sampleMatched(matched, ranges.count)
    }
}
