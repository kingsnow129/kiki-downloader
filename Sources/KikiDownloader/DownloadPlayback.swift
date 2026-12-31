import Foundation

private struct PlaybackRegion {
    let start: Int64
    let end: Int64
    let url: URL
    let fileOffset: Int64
}

enum DownloadPlaybackError: LocalizedError {
    case unavailable, changed, invalidData, missingData, cancelled

    var errorDescription: String? {
        switch self {
        case .unavailable: return "下载任务已停止或不可用，无法继续播放。"
        case .changed: return "下载内容或保存方式已改变，请重新打开播放器。"
        case .invalidData: return "无法确认已下载的数据，已停止播放。"
        case .missingData: return "已下载的数据无法读取，请重新打开播放器。"
        case .cancelled: return "播放已停止。"
        }
    }
}

struct PlaybackRead {
    let url: URL
    let offset: Int64
    let length: Int
}

enum DownloadPlaybackRanges {
    static let supportedExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mpeg", "mpg"
    ]

    static func canPlay(_ item: DownloadItem) -> Bool {
        supportedExtensions.contains(URL(fileURLWithPath: item.name).pathExtension.lowercased())
            && item.expected > 0
            && [.queued, .downloading, .waitingRetry, .pausing, .paused, .finishing].contains(item.status)
    }

    static func read(for item: DownloadItem, at offset: Int64, maximum: Int) throws -> PlaybackRead? {
        guard offset >= 0, offset < item.expected, maximum > 0 else { throw DownloadPlaybackError.invalidData }
        let regions = try regions(for: item)
        guard let region = regions.first(where: { $0.start <= offset && offset < $0.end }) else { return nil }
        let length = min(Int64(maximum), region.end - offset)
        return PlaybackRead(url: region.url, offset: region.fileOffset + offset - region.start, length: Int(length))
    }

    private static func fileSize(_ url: URL) throws -> Int64? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = attributes[.size] as? NSNumber, number.int64Value >= 0 else {
            throw DownloadPlaybackError.invalidData
        }
        return number.int64Value
    }

    private static func regions(for item: DownloadItem) throws -> [PlaybackRegion] {
        if item.status == .completed {
            guard let url = item.destination, let size = try fileSize(url), size == item.expected else {
                throw DownloadPlaybackError.invalidData
            }
            return [PlaybackRegion(start: 0, end: size, url: url, fileOffset: 0)]
        }
        guard [.queued, .downloading, .waitingRetry, .pausing, .paused, .finishing].contains(item.status) else {
            throw DownloadPlaybackError.unavailable
        }
        if let segments = item.segments {
            var next: Int64 = 0
            for segment in segments {
                guard segment.start == next, segment.end >= segment.start, segment.end < item.expected else {
                    throw DownloadPlaybackError.invalidData
                }
                next = segment.end + 1
            }
            guard next == item.expected else { throw DownloadPlaybackError.invalidData }
            if item.sharedStorage == true {
                return try SharedParallelStorage.readRanges(item: item, segments: segments).map { range in
                    PlaybackRegion(start: range.start, end: range.end,
                                   url: item.partialURL, fileOffset: range.start)
                }
            }
            return try segments.indices.compactMap { index in
                let segment = segments[index]
                let url = item.segmentURL(index)
                let size = try fileSize(url) ?? 0
                guard size <= segment.end - segment.start + 1 else { throw DownloadPlaybackError.invalidData }
                guard size > 0 else { return nil }
                return PlaybackRegion(start: segment.start, end: segment.start + size, url: url, fileOffset: 0)
            }
        }
        guard item.received >= 0, item.received <= item.expected else { throw DownloadPlaybackError.invalidData }
        let actualSize = try fileSize(item.partialURL) ?? 0
        guard actualSize >= item.received else { throw DownloadPlaybackError.invalidData }
        guard item.received > 0 else { return [] }
        return [PlaybackRegion(start: 0, end: item.received, url: item.partialURL, fileOffset: 0)]
    }
}

final class PlaybackStream: @unchecked Sendable {
    private let condition = NSCondition()
    private var item: DownloadItem
    let size: Int64
    private let requestPriority: ((Int64) -> Void)?
    private let requestProbe: ((Int64, Int64) -> Void)?
    private var failure: Error?
    private var waitingCount = 0

    init(item: DownloadItem, requestPriority: ((Int64) -> Void)? = nil,
         requestProbe: ((Int64, Int64) -> Void)? = nil) {
        self.item = item
        size = item.expected
        self.requestPriority = requestPriority
        self.requestProbe = requestProbe
    }

    func update(_ next: DownloadItem?) {
        condition.lock()
        defer { condition.unlock() }
        guard failure == nil else { return }
        guard let next, next.expected == item.expected, next.received >= item.received else {
            failure = DownloadPlaybackError.changed
            condition.broadcast()
            return
        }
        let resumeIdentity = CloudResumeIdentity(item)
        let rebound = item.sharedStorage == true && next.sharedStorage == true
            && item.segments == next.segments && resumeIdentity != nil
            && resumeIdentity == CloudResumeIdentity(next)
            && next.checkpointValidator != nil
            && next.checkpointValidator == (item.checkpointValidator ?? item.validator)
        if next.status != .completed && next.validator != item.validator && !rebound {
            failure = DownloadPlaybackError.changed
        } else if next.status != .completed && (next.segments != item.segments
                                                || next.sharedStorage != item.sharedStorage) {
            let migrating = item.isCloudTask && item.segments == nil && item.sharedStorage != true
                && next.sharedStorage == true && next.segments != nil
            let prefix = next.segments.flatMap { try? SharedParallelStorage.readRanges(item: next, segments: $0).first }
            if migrating, item.received == 0 || (prefix?.start == 0 && (prefix?.end ?? 0) >= item.received) {
                item = next
            } else {
                failure = DownloadPlaybackError.changed
            }
        } else if [.cancelled, .cancelling, .failed].contains(next.status) {
            failure = DownloadPlaybackError.unavailable
        } else {
            item = next
        }
        condition.broadcast()
    }

    func stop() {
        condition.lock()
        failure = DownloadPlaybackError.cancelled
        condition.broadcast()
        condition.unlock()
    }

    func fail(_ error: Error) {
        condition.lock()
        if failure == nil { failure = error }
        condition.broadcast()
        condition.unlock()
    }

    var errorMessage: String? {
        condition.lock()
        defer { condition.unlock() }
        if failure is CancellationError { return nil }
        return failure?.localizedDescription
    }

    var isWaiting: Bool {
        condition.lock()
        defer { condition.unlock() }
        return waitingCount > 0
    }

    func check() throws {
        condition.lock()
        defer { condition.unlock() }
        if let failure { throw failure }
    }

    func prioritize(at offset: Int64, probeEnd: Int64? = nil) {
        if let probeEnd, let requestProbe { requestProbe(offset, probeEnd) }
        else { requestPriority?(offset) }
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, maximum: Int,
              cancelled: (() -> Bool)? = nil, probeEnd: Int64? = nil) throws -> Int {
        condition.lock()
        var lastRequest = Date.distantPast
        var waiting = false
        defer {
            if waiting { waitingCount -= 1 }
            condition.unlock()
        }
        while true {
            if let failure { throw failure }
            if cancelled?() == true { throw DownloadPlaybackError.cancelled }
            if offset == item.expected { return 0 }
            guard let region = try DownloadPlaybackRanges.read(for: item, at: offset, maximum: maximum) else {
                if !waiting {
                    waiting = true
                    waitingCount += 1
                }
                if Date().timeIntervalSince(lastRequest) >= 1 {
                    lastRequest = Date()
                    prioritize(at: offset, probeEnd: probeEnd)
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.25))
                continue
            }
            let file = try FileHandle(forReadingFrom: region.url)
            do {
                try file.seek(toOffset: UInt64(region.offset))
                let data = try file.read(upToCount: region.length) ?? Data()
                try file.close()
                guard data.count == region.length else { throw DownloadPlaybackError.missingData }
                data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
                return data.count
            } catch {
                try? file.close()
                throw error
            }
        }
    }
}
