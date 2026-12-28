import Foundation

final class CloudPlaybackProbe: NSObject, URLSessionDataDelegate {
    private let url: URL
    private let cookies: CloudCookieJar
    private let validator: String
    private let expected: Int64
    private let completion: (Result<Void, Error>) -> Void
    private let queue = OperationQueue()
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var finished = false

    init(url: URL, cookies: CloudCookieJar, validator: String, expected: Int64,
         configuration: URLSessionConfiguration, completion: @escaping (Result<Void, Error>) -> Void) {
        self.url = url
        self.cookies = cookies
        self.validator = validator
        self.expected = expected
        self.completion = completion
        super.init()
        queue.maxConcurrentOperationCount = 1
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func start() {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let safe = shareRedirectRequest(request, cookies: cookies) else {
            finish(.failure(CloudPlaybackProbeError.unavailable))
            return
        }
        request = safe
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue(validator, forHTTPHeaderField: "If-Range")
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func cancel() {
        task?.cancel()
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard var safe = shareRedirectRequest(request, cookies: cookies) else {
            completionHandler(nil)
            return
        }
        safe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        safe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        safe.setValue(validator, forHTTPHeaderField: "If-Range")
        completionHandler(safe)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let result: Result<Void, Error>
        if let http = response as? HTTPURLResponse, http.statusCode == 429 {
            result = .failure(RateLimitError.from(http))
        } else if let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let range = http.value(forHTTPHeaderField: "Content-Range").flatMap(DownloadResponsePlan.parseContentRange),
                  range.start == 0, range.end == 0, range.total == expected,
                  http.expectedContentLength < 0 || http.expectedContentLength == 1,
                  http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
                  http.value(forHTTPHeaderField: validator.hasPrefix("\"") ? "ETag" : "Last-Modified") == validator,
                  http.url == url {
            result = .success(())
        } else {
            result = .failure(CloudPlaybackProbeError.unavailable)
        }
        completionHandler(.cancel)
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        session.invalidateAndCancel()
        DispatchQueue.main.async { self.completion(result) }
    }
}

private enum CloudPlaybackProbeError: LocalizedError {
    case unavailable

    var errorDescription: String? { "网盘未提供可安全验证的范围响应，将继续顺序下载。" }
}
