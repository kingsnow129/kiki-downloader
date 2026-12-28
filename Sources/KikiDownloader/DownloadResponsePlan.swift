import Foundation

struct RateLimitError: LocalizedError {
    let retryAfter: Date?
    let message: String

    var errorDescription: String? { message }

    static func retryAfter(from response: HTTPURLResponse, now: Date = Date()) -> Date? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard let seconds = Double(raw), seconds.isFinite, seconds <= 315_360_000 else {
                return .distantFuture
            }
            return now.addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        return formatter.date(from: raw)
    }

    static func from(_ response: HTTPURLResponse) -> RateLimitError {
        RateLimitError(retryAfter: retryAfter(from: response), message: "服务器限制请求频率（HTTP 429）。")
    }
}

struct DownloadResponsePlan {
    let restart: Bool
    let total: Int64
    let validator: String?
    let alreadyComplete: Bool

    init(response: HTTPURLResponse, offset: Int64, validator previousValidator: String?) throws {
        let etag = response.value(forHTTPHeaderField: "ETag")
        let modified = response.value(forHTTPHeaderField: "Last-Modified")
        if response.statusCode == 416 {
            let returned = previousValidator?.hasPrefix("\"") == true ? etag : modified
            guard offset > 0, let previousValidator, returned == previousValidator,
                  let range = response.value(forHTTPHeaderField: "Content-Range"),
                  range.lowercased() == "bytes */\(offset)" else {
                throw ResponseFailure.invalidRange
            }
            restart = false
            total = offset
            validator = previousValidator
            alreadyComplete = true
            return
        }
        guard (200...299).contains(response.statusCode) else {
            throw ResponseFailure.http(response.statusCode)
        }
        if let encoding = response.value(forHTTPHeaderField: "Content-Encoding"),
           encoding.lowercased() != "identity" {
            throw ResponseFailure.encoded
        }

        let newValidator = Self.strongValidator(response)
        alreadyComplete = false

        if response.statusCode == 206 {
            guard offset > 0, let previousValidator,
                  let range = response.value(forHTTPHeaderField: "Content-Range"),
                  let parsed = Self.parseContentRange(range), parsed.start == offset,
                  parsed.end < parsed.total,
                  response.expectedContentLength < 0 ||
                    response.expectedContentLength == parsed.end - parsed.start + 1 else {
                throw ResponseFailure.invalidRange
            }
            let returnedValidator = previousValidator.hasPrefix("\"") ? etag : modified
            if let returnedValidator, returnedValidator != previousValidator {
                throw ResponseFailure.invalidRange
            }
            restart = false
            total = parsed.total
            validator = previousValidator
        } else {
            restart = true
            total = max(response.expectedContentLength, 0)
            validator = newValidator
        }
    }

    static func parseContentRange(_ value: String) -> (start: Int64, end: Int64, total: Int64)? {
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/", maxSplits: 1)
        guard rangeAndTotal.count == 2, let total = Int64(rangeAndTotal[1]) else { return nil }
        let range = rangeAndTotal[0].split(separator: "-", maxSplits: 1)
        guard range.count == 2, let start = Int64(range[0]), let end = Int64(range[1]),
              start >= 0, end >= start, total > 0 else { return nil }
        return (start, end, total)
    }

    static func strongValidator(_ response: HTTPURLResponse) -> String? {
        let etag = response.value(forHTTPHeaderField: "ETag")
        let strongETag = etag.flatMap { value in
            value.hasPrefix("\"") && value.hasSuffix("\"") ? value : nil
        }
        return strongETag ?? strongLastModified(response.value(forHTTPHeaderField: "Last-Modified"),
                                                response: response)
    }

    private static func strongLastModified(_ modified: String?, response: HTTPURLResponse) -> String? {
        guard let modified, let date = response.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        guard let lastModified = formatter.date(from: modified),
              let responseDate = formatter.date(from: date),
              responseDate.timeIntervalSince(lastModified) >= 60 else { return nil }
        return modified
    }
}

private enum ResponseFailure: LocalizedError {
    case http(Int), encoded, invalidRange

    var errorDescription: String? {
        switch self {
        case .http(let code): return "服务器返回 HTTP \(code)，文件未保存。"
        case .encoded: return "服务器返回了不支持的内容编码，无法安全下载。"
        case .invalidRange: return "服务器返回的续传范围不正确，已停止以避免文件损坏。"
        }
    }
}
