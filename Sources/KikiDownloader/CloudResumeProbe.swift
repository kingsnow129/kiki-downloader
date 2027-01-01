import Foundation

struct CloudResumeResponse {
    let url: URL
    let validator: String
    let connectionLimit: Int
}

struct VerifiedCloudLink {
    let url: URL
    let cookies: CloudCookieJar
}

struct VerifiedCloudLinkPool {
    let links: [VerifiedCloudLink]
    let response: CloudResumeResponse
}

final class CloudResumeProbe: NSObject, URLSessionDataDelegate {
    private let url: URL
    private let cookies: CloudCookieJar
    private let expected: Int64
    private let queue = OperationQueue()
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var completion: ((Result<CloudResumeResponse, Error>) -> Void)?
    private var cancelled = false
    private var finished = false
    private var connectionLimit = Int.max

    init(url: URL, cookies: CloudCookieJar, expected: Int64, configuration: URLSessionConfiguration) {
        self.url = url
        self.cookies = cookies
        self.expected = expected
        super.init()
        queue.maxConcurrentOperationCount = 1
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func run() async throws -> CloudResumeResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    self.completion = { continuation.resume(with: $0) }
                    guard !self.cancelled else {
                        self.finish(.failure(CancellationError()))
                        return
                    }
                    let request = URLRequest(url: self.url, cachePolicy: .reloadIgnoringLocalCacheData)
                    guard var safe = shareRedirectRequest(request, cookies: self.cookies) else {
                        self.finish(.failure(CloudResumeProbeError.unavailable))
                        return
                    }
                    safe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    safe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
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

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        do {
            connectionLimit = try effectiveConnectionLimit(connectionLimit, provider: cookies.provider,
                                                           urls: [response.url, request.url].compactMap { $0 })
        } catch {
            completionHandler(nil)
            finish(.failure(error))
            return
        }
        guard var safe = shareRedirectRequest(request, cookies: cookies) else {
            completionHandler(nil)
            return
        }
        safe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        safe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        completionHandler(safe)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let result: Result<CloudResumeResponse, Error>
        if let http = response as? HTTPURLResponse, http.statusCode == 429 {
            result = .failure(RateLimitError.from(http))
        } else if let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let range = http.value(forHTTPHeaderField: "Content-Range").flatMap(DownloadResponsePlan.parseContentRange),
                  range.start == 0, range.end == 0, range.total == expected,
                  http.expectedContentLength < 0 || http.expectedContentLength == 1,
                  http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
                  let validator = DownloadResponsePlan.strongValidator(http),
                  let finalURL = http.url, finalURL.scheme?.lowercased() == "https",
                  finalURL.host != nil, finalURL.user == nil, finalURL.password == nil {
            do {
                let limit = try effectiveConnectionLimit(connectionLimit, provider: cookies.provider,
                                                         urls: [url, finalURL])
                result = .success(CloudResumeResponse(url: finalURL, validator: validator, connectionLimit: limit))
            } catch {
                result = .failure(error)
            }
        } else {
            result = .failure(CloudResumeProbeError.unavailable)
        }
        completionHandler(.cancel)
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<CloudResumeResponse, Error>) {
        guard !finished, let completion else { return }
        finished = true
        self.completion = nil
        task?.cancel()
        session.invalidateAndCancel()
        completion(result)
    }
}

private enum CloudResumeProbeError: LocalizedError {
    case unavailable

    var errorDescription: String? { "新链接未提供可验证的文件大小、范围或文件标识，已保留原进度。" }
}
