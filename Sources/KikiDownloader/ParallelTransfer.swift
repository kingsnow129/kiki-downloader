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

struct LinkPoolSpeedMonitor {
    let floor: Double
    private var started: TimeInterval?
    private var lastTime: TimeInterval?
    private var lastBytes: Int64 = 0
    private var peak: Double = 0
    private var lowSamples = 0

    mutating func sample(time: TimeInterval, bytes: Int64, limited: Bool) -> Bool {
        guard let lastTime, let started, time > lastTime, bytes >= lastBytes else {
            self.started = time
            self.lastTime = time
            lastBytes = bytes
            peak = 0
            lowSamples = 0
            return false
        }
        let speed = Double(bytes - lastBytes) / (time - lastTime)
        self.lastTime = time
        lastBytes = bytes
        if limited {
            self.started = time
            peak = 0
            lowSamples = 0
            return false
        }
        peak = max(peak, speed)
        if time - started >= 12, peak >= floor, speed < floor || speed < peak * 0.3 {
            lowSamples += 1
        } else {
            lowSamples = 0
        }
        guard lowSamples >= 3 else { return false }
        self.started = time
        peak = 0
        lowSamples = 0
        return true
    }
}

struct SlowConnectionMonitor {
    private struct Sample {
        var time: TimeInterval
        var bytes: Int64
        var slowRounds: Int
    }

    private var samples: [Int: Sample] = [:]

    mutating func sample(time: TimeInterval, bytes: [Int: Int64], limited: Bool) -> [Int] {
        if limited {
            samples.removeAll()
            return []
        }
        var rates: [Int: Double] = [:]
        for (id, written) in bytes {
            if let previous = samples[id], time > previous.time, written >= previous.bytes {
                rates[id] = Double(written - previous.bytes) / (time - previous.time)
            }
        }
        let fastest = rates.values.max() ?? 0
        var next: [Int: Sample] = [:]
        var slow: [Int] = []
        for (id, written) in bytes {
            let rate = rates[id]
            let isSlow = fastest >= 128 * 1024 && rate.map { $0 < 16 * 1024 && $0 < fastest * 0.1 } == true
            let rounds = isSlow ? (samples[id]?.slowRounds ?? 0) + 1 : 0
            next[id] = Sample(time: time, bytes: written, slowRounds: rounds)
            if rounds >= 5 { slow.append(id) }
        }
        samples = next
        return slow
    }
}

/// Follows GeZi's behaviour: back off only when total speed leaves its usual range and at least
/// half of the streams lag far behind the median, then keep, undo or repeat based on the result.
struct AdaptiveCloudConcurrency {
    let maximum: Int
    private(set) var target: Int
    private var previous: [Int: (time: TimeInterval, bytes: Int64)] = [:]
    private var mean = 0.0
    private var variance = 0.0
    private var samples = 0
    private var slowRounds = 0
    private var recoveryRounds = 0
    private var systemicSlow = false
    private var reduced = false
    private var trialRounds = 0
    private var trialEntrySpeed = 0.0
    private var trialStarted: TimeInterval = 0
    private var failures = 0
    private var blockedUntil: TimeInterval = 0

    init(maximum: Int) {
        self.maximum = maximum
        target = maximum
    }

    var baselineSamples: Int { samples }
    var isThrottled: Bool { systemicSlow || reduced }
    var isReduced: Bool { reduced }

    /// `bytes` holds the bytes received so far by each active stream. `streams` is how many
    /// can run at once when the connection ramp allows fewer than `target`.
    mutating func sample(time: TimeInterval, bytes: [Int: Int64], limited: Bool,
                         streams: Int? = nil) -> Int? {
        if limited {
            let changed = target != maximum
            self = AdaptiveCloudConcurrency(maximum: maximum)
            return changed ? maximum : nil
        }
        let speeds = bytes.compactMap { id, written -> Double? in
            guard let last = previous[id], time > last.time, written >= last.bytes else { return nil }
            return Double(written - last.bytes) / (time - last.time)
        }.sorted()
        previous = bytes.mapValues { (time, $0) }
        // Fewer streams than requested means the file is ending, not that the server is slow.
        guard speeds.count >= 2, bytes.count >= min(target, streams ?? target) else {
            slowRounds = 0
            return nil
        }
        let total = speeds.reduce(0, +)
        let noise = variance.squareRoot()
        var result: Int?
        if reduced {
            trialRounds += 1
            if trialRounds >= 3, total > trialEntrySpeed + noise {
                failures = 0
                result = restore(time: time, worse: false)
            } else if trialRounds >= 3, total < trialEntrySpeed - noise {
                failures += 1
                result = restore(time: time, worse: true)
            } else if trialRounds >= 4 {
                if target > 1 {
                    target /= 2
                    beginTrial(time: time, speed: total)
                    result = target
                } else {
                    result = restore(time: time, worse: false)
                }
            }
        }
        let median = (speeds[(speeds.count - 1) / 2] + speeds[speeds.count / 2]) / 2
        let lagging = total > 0 ? speeds.filter { $0 < median * 0.5 }.count : speeds.count
        let slow = samples >= 2 && lagging * 2 >= speeds.count && (total <= 0 || total < mean - noise)
        if slow {
            slowRounds += 1
            recoveryRounds = 0
            if slowRounds >= 2 { systemicSlow = true }
        } else {
            slowRounds = 0
            if systemicSlow {
                recoveryRounds = total >= mean && total > 0 ? recoveryRounds + 1 : 0
                if recoveryRounds >= 2 {
                    systemicSlow = false
                    recoveryRounds = 0
                    if reduced { result = restore(time: time, worse: false) }
                }
            }
        }
        if !systemicSlow, !slow, !reduced, total > 0 {
            samples += 1
            let delta = total - mean
            mean += delta / Double(samples)
            variance = samples > 1
                ? (variance * Double(samples - 1) + delta * (total - mean)) / Double(samples) : 0
        }
        if result == nil, systemicSlow, !reduced, total > 0, target > 1, time >= blockedUntil {
            reduced = true
            target /= 2
            beginTrial(time: time, speed: total)
            result = target
        }
        return result
    }

    private mutating func beginTrial(time: TimeInterval, speed: Double) {
        trialRounds = 0
        trialEntrySpeed = speed
        trialStarted = time
    }

    private mutating func restore(time: TimeInterval, worse: Bool) -> Int {
        let duration = max(1, time - trialStarted)
        let shift = min(10, worse ? failures : max(1, failures))
        blockedUntil = time + duration * Double(1 << shift)
        reduced = false
        target = maximum
        return maximum
    }
}

/// GeZi starts with about twice the square root of the concurrency limit. Each connection is
/// its own URLSession, because one session may put every HTTP/2 request on a single TCP connection.
func initialConnectionCount(limit: Int) -> Int {
    min(limit, max(1, 2 * Int(Double(limit).squareRoot())))
}

/// GeZi's connection ramp: double while the trial is clearly faster than usual,
/// otherwise go back and wait longer after every failure.
struct ConnectionClimber {
    let maximum: Int
    private(set) var count: Int
    private var previous: (time: TimeInterval, total: Int64)?
    private var speeds: [Double] = []
    private var peak = 0.0
    private var trial: (from: Int, started: TimeInterval, speed: Double, bandwidth: Bool, speeds: [Double])?
    private var failures = 0
    private var blockedUntil: TimeInterval = 0
    private var bandwidthFailures = 0
    private var bandwidthBlockedUntil: TimeInterval = 0
    private var bandwidthCeiling: Int?
    private var idleSince: TimeInterval?
    private var errorCount = 0
    private var errorWindowStart: TimeInterval = 0

    init(maximum: Int) {
        self.maximum = maximum
        count = initialConnectionCount(limit: maximum)
    }

    private var window: TimeInterval { max(2, log2(Double(max(2, speeds.count))).rounded(.up)) }

    /// Returns true when `count` changed. `multiplexed` means HTTP/2, where connections
    /// carry several requests and idle ones cost little.
    mutating func sample(time: TimeInterval, total: Int64, active: Int, suspended: Bool,
                         multiplexed: Bool = false) -> Bool {
        let last = previous
        previous = (time, total)
        if suspended {
            previous = nil
            idleSince = nil
            guard let trial else { return false }
            count = trial.from
            self.trial = nil
            return true
        }
        if !multiplexed, trial == nil, speeds.count >= 2, count >= 2, active * 2 < count {
            guard let since = idleSince else {
                idleSince = time
                return false
            }
            guard time - since >= window else { return false }
            idleSince = nil
            count = max(active + active / 2, count / 2, 1)
            return true
        }
        idleSince = nil
        guard let last, time > last.time, total > last.total else { return false }
        let speed = Double(total - last.total) / (time - last.time)
        let mean = speeds.isEmpty ? speed : speeds.reduce(0, +) / Double(speeds.count)
        let noise = speeds.isEmpty ? 0
            : (speeds.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(speeds.count)).squareRoot()
        if var current = trial {
            current.speeds.append(speed)
            trial = current
            guard current.speeds.count >= 3 else { return false }
            trial = nil
            let result = current.speeds.reduce(0, +) / Double(current.speeds.count)
            if result > (current.bandwidth ? current.speed : mean) + noise {
                if current.bandwidth { bandwidthFailures = 0 } else { failures = 0 }
                speeds = current.speeds
                peak = max(peak, result)
                return false
            }
            count = current.from
            let duration = time - current.started
            if current.bandwidth {
                bandwidthFailures += 1
                bandwidthBlockedUntil = time + duration * Double(1 << min(10, bandwidthFailures))
                if bandwidthFailures >= 2 { bandwidthCeiling = current.from }
            } else {
                failures += 1
                blockedUntil = time + duration * Double(1 << min(10, failures))
            }
            return true
        }
        speeds = Array((speeds + [speed]).suffix(8))
        // At peak speed HTTP/2 only tries half as many extra connections, to find more bandwidth.
        let bandwidth = multiplexed && speed >= peak
        peak = max(peak, speed)
        let ceiling = bandwidth ? min(maximum, bandwidthCeiling ?? maximum) : maximum
        guard active >= count, speeds.count >= 2, count < ceiling,
              time >= (bandwidth ? bandwidthBlockedUntil : blockedUntil) else { return false }
        trial = (count, time, speed, bandwidth, [])
        count = min(ceiling, bandwidth ? count + max(1, count / 2) : count * 2)
        return true
    }

    /// HTTP/1.1: repeated connection errors halve the connections.
    mutating func connectionFailed(time: TimeInterval) -> Bool {
        if time - errorWindowStart >= window {
            errorWindowStart = time
            errorCount = 0
        }
        errorCount += 1
        guard errorCount >= max(2, Int(Double(count).squareRoot().rounded(.up))) else { return false }
        errorCount = 0
        let previousCount = trial?.from ?? count
        trial = nil
        count = max(1, previousCount / 2)
        failures += 1
        blockedUntil = time + window * Double(1 << min(10, failures))
        return true
    }

    /// Adds connections without a trial when the per-connection stream limit leaves requests waiting.
    mutating func expand(to needed: Int) -> Bool {
        let next = min(maximum, needed, count * 2)
        guard trial == nil, next > count else { return false }
        count = next
        return true
    }
}

/// GeZi's HTTP/2 streams per connection: halved after errors, restored with backoff,
/// and steered by the global speed limit.
struct StreamBudget {
    private let initial: Int
    private(set) var perConnection: Int
    private var ceiling: Int?
    private var failures = 0
    private var blockedUntil: TimeInterval = 0

    init(perConnection: Int) {
        initial = max(1, perConnection)
        self.perConnection = initial
    }

    mutating func connectionFailed(time: TimeInterval) {
        guard time >= blockedUntil else { return }
        perConnection = max(1, perConnection / 2)
        ceiling = perConnection
        failures += 1
        blockedUntil = time + Double(1 << min(10, failures))
    }

    mutating func recover(time: TimeInterval) {
        guard let current = ceiling else {
            perConnection = initial
            return
        }
        guard time >= blockedUntil else { return }
        let next = min(initial, current * 2)
        perConnection = next
        ceiling = next < initial ? next : nil
        blockedUntil = time + Double(1 << min(10, max(1, failures)))
    }

    mutating func pace(speed: Double, limit: Double) {
        if speed < limit { perConnection = min(ceiling ?? initial, perConnection * 2) }
        else if speed > limit { perConnection = max(1, perConnection / 2) }
    }
}

/// Reads the protocol the server negotiates, which URLSession only reports after a request.
private final class ProtocolProbe: NSObject, URLSessionDataDelegate {
    private let cookies: CloudCookieJar
    private let completion: (Bool) -> Void
    private var protocolName: String?
    private var responded = false

    init(cookies: CloudCookieJar, completion: @escaping (Bool) -> Void) {
        self.cookies = cookies
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(shareRedirectRequest(request, cookies: cookies))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        responded = true
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        protocolName = metrics.transactionMetrics.last?.networkProtocolName
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // With no answer at all, assume HTTP/1.1 and ramp up carefully.
        completion(protocolName.map { $0.hasPrefix("http/1") } ?? !responded)
    }
}

/// Finds connections that receive nothing while others keep working.
struct ConnectionHealthMonitor {
    private var stalledRounds: [Int: Int] = [:]

    mutating func sample(progress: [Int: Int64], rounds: Int) -> [Int] {
        guard progress.values.contains(where: { $0 > 0 }) else {
            stalledRounds.removeAll()
            return []
        }
        var dead: [Int] = []
        var next: [Int: Int] = [:]
        for (connection, bytes) in progress where bytes == 0 {
            let count = stalledRounds[connection, default: 0] + 1
            if count >= rounds { dead.append(connection) } else { next[connection] = count }
        }
        stalledRounds = next
        return dead.sorted()
    }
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
    var id = 0
    var session = 0
    let index: Int
    let start: Int64
    /// `end` moves down when the tail is handed to another request; the server still sends `requestedEnd`.
    var end: Int64
    let requestedEnd: Int64
    var truncated = false
    var healthBytes: Int64?
    let poolIndex: Int?
    var written: Int64
    var lastSync: Int64
    var file: FileHandle?
    var reprioritized = false
    var pendingRateCallbacks = 0
    var deferredCompletion: (URLSession, URLSessionTask, Error?)?

    init(task: URLSessionDataTask, index: Int, start: Int64, end: Int64, written: Int64,
         poolIndex: Int? = nil) {
        self.task = task
        self.index = index
        self.start = start
        self.end = end
        self.requestedEnd = end
        self.poolIndex = poolIndex
        self.written = written
        self.lastSync = written
    }
}

final class ParallelTransfer: NSObject, URLSessionDataDelegate {
    private let item: DownloadItem
    private let segments: [DownloadSegment]
    private let validator: String
    private let cloudCookies: CloudCookieJar?
    private let linkPool: VerifiedCloudLinkPool?
    private let requestURL: URL
    private let usedCachedLink: Bool
    private let usedAlternateLink: Bool
    private let connectionLimit: Int
    private var targetConnectionLimit: Int
    private let bufferBudget: WriteBufferBudget?
    private let rateLimiter: GlobalDownloadRateLimiter
    private let bufferMegabytes: Int
    private let progress: (Int64) -> Void
    private let completed: (ParallelResult) -> Void
    private let queue = OperationQueue()
    private var sessions: [URLSession] = []
    private let sessionConfiguration: URLSessionConfiguration
    private var climber: ConnectionClimber?
    private var streamBudget: StreamBudget?
    private var failedOffsets: [Int64: Int] = [:]
    private var pacedBytes: (time: TimeInterval, total: Int64)?
    private var protocolSession: URLSession?
    /// nil until the protocol probe answers; treated like HTTP/1.1 until then.
    private var isHTTP1: Bool? = false
    private var active: [ObjectIdentifier: SegmentTransfer] = [:]
    private var nextTransferID = 0
    private var sizes: [Int64]
    private var stopping: ParallelResult?
    private var ended = false
    private var lastUpdate = Date.distantPast
    private var sharedStorage: SharedParallelStorage?
    private var storageFailure = false
    private var flushTimer: DispatchSourceTimer?
    private var speedTimer: DispatchSourceTimer?
    private var poolOffset = 0
    private var speedMonitor: LinkPoolSpeedMonitor?
    private var slowConnectionMonitor = SlowConnectionMonitor()
    private var slowReconnects: [Int: Int] = [:]
    private var healthMonitor = ConnectionHealthMonitor()
    private var retiredSessions = 0
    private var adaptiveConcurrency: AdaptiveCloudConcurrency?
    private let notice: (String) -> Void
    private var playbackWindow: StoredRange?
    private var probeWindow: StoredRange?
    private var playbackScheduling = false

    init(item: DownloadItem, segments: [DownloadSegment], validator: String,
         configuration: URLSessionConfiguration = .default,
         cloudCookies: CloudCookieJar? = nil, requestURL: URL? = nil, usedCachedLink: Bool = false,
         linkPool: VerifiedCloudLinkPool? = nil,
         usedAlternateLink: Bool = false, connectionLimit: Int = 4,
         bufferBudget: WriteBufferBudget? = nil, rateLimiter: GlobalDownloadRateLimiter,
         bufferMegabytes: Int = 0,
         progress: @escaping (Int64) -> Void, notice: @escaping (String) -> Void,
         completed: @escaping (ParallelResult) -> Void) {
        self.item = item
        self.segments = segments
        self.validator = validator
        self.cloudCookies = cloudCookies
        self.linkPool = linkPool
        self.requestURL = requestURL ?? item.url
        self.usedCachedLink = usedCachedLink
        self.usedAlternateLink = usedAlternateLink
        self.connectionLimit = connectionLimit
        self.targetConnectionLimit = connectionLimit
        self.bufferBudget = bufferBudget
        self.rateLimiter = rateLimiter
        self.bufferMegabytes = bufferMegabytes
        self.progress = progress
        self.notice = notice
        self.completed = completed
        self.sizes = Array(repeating: 0, count: segments.count)
        self.sessionConfiguration = configuration
        super.init()
        // Up to four requests get one connection each, so the protocol makes no difference.
        if cloudCookies != nil, connectionLimit > 4 {
            climber = ConnectionClimber(maximum: connectionLimit)
            let connections = initialConnectionCount(limit: connectionLimit)
            streamBudget = StreamBudget(perConnection: (connectionLimit + connections - 1) / connections)
            isHTTP1 = nil
        }
        if cloudCookies != nil, item.sharedStorage == true {
            adaptiveConcurrency = AdaptiveCloudConcurrency(maximum: connectionLimit)
        }
        if linkPool != nil {
            let floor: Double
            switch item.cloud {
            case .quark: floor = 5 * 1024 * 1024
            case .uc, .mobile: floor = 2 * 1024 * 1024
            case .xunlei: floor = 512 * 1024
            default: floor = 1024 * 1024
            }
            speedMonitor = LinkPoolSpeedMonitor(floor: floor)
        }
        queue.maxConcurrentOperationCount = 1
        configuration.httpMaximumConnectionsPerHost = cloudCookies == nil ? connectionLimit : 1
        if cloudCookies != nil {
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
        }
        addSessions()
    }

    private var connectionCount: Int {
        guard cloudCookies != nil else { return 1 }
        let full = climber?.count ?? connectionLimit
        // Throttling closes connections in proportion to the streams it removes.
        return max(1, (full * targetConnectionLimit + connectionLimit - 1) / connectionLimit)
    }

    private var streamLimit: Int {
        guard isHTTP1 == false else { return min(targetConnectionLimit, connectionCount) }
        guard let streamBudget else { return targetConnectionLimit }
        return min(targetConnectionLimit, connectionCount * streamBudget.perConnection)
    }

    /// Like GeZi, drops a failed connection and resumes its range while others keep receiving.
    private func recoverConnection(_ transfer: SegmentTransfer) -> Bool {
        let offset = transfer.start + transfer.written
        guard cloudCookies != nil, playbackScheduling, failedOffsets[offset, default: 0] < 2,
              active.values.contains(where: { $0.written > 0 }) else { return false }
        failedOffsets[offset, default: 0] += 1
        let time = ProcessInfo.processInfo.systemUptime
        if isHTTP1 == true {
            _ = climber?.connectionFailed(time: time)
        } else {
            streamBudget?.connectionFailed(time: time)
        }
        // Requests already running on the old session are allowed to finish.
        let old = sessions.indices.contains(transfer.session) ? sessions[transfer.session] : nil
        if let old {
            sessions[transfer.session] = URLSession(configuration: old.configuration,
                                                    delegate: self, delegateQueue: queue)
            old.finishTasksAndInvalidate()
        }
        return true
    }

    /// Steers HTTP/2 streams by the global speed limit, or restores them after errors.
    private func tuneStreams(time: TimeInterval, limited: Bool) {
        guard isHTTP1 == false, streamBudget != nil else { return }
        let total = sizes.reduce(0, +)
        let last = pacedBytes
        pacedBytes = (time, total)
        let rate = rateLimiter.bytesPerSecond
        if rate > 0, let last, time > last.time {
            streamBudget?.pace(speed: Double(total - last.total) / (time - last.time), limit: Double(rate))
        } else if !limited, let perConnection = streamBudget?.perConnection {
            streamBudget?.recover(time: time)
            _ = climber?.expand(to: (connectionLimit + perConnection - 1) / perConnection)
        }
    }

    private func addSessions() {
        while sessions.count < connectionCount {
            sessions.append(URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: queue))
        }
    }

    private func closeIdleSessions() {
        while sessions.count > connectionCount,
              !active.values.contains(where: { $0.session == sessions.count - 1 }) {
            sessions.removeLast().finishTasksAndInvalidate()
        }
    }

    private func probeProtocol() throws {
        guard isHTTP1 == nil, let cloudCookies else { return }
        var probe = try request(start: 0, end: 0, poolIndex: nil)
        probe.timeoutInterval = 15
        let delegate = ProtocolProbe(cookies: cloudCookies) { [weak self] isHTTP1 in
            guard let self, !self.ended, self.stopping == nil else { return }
            self.isHTTP1 = isHTTP1
            do {
                try self.applyConnectionLimits()
            } catch {
                self.stopAll(.failed("调整下载并发失败：\(error.localizedDescription)"))
            }
        }
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: queue)
        protocolSession = session
        session.dataTask(with: probe).resume()
        session.finishTasksAndInvalidate()
    }

    /// Cancels requests above the stream limit, or fills newly available slots.
    private func applyConnectionLimits() throws {
        let running = active.values.filter { !$0.reprioritized }
        if running.count > streamLimit {
            try sharedStorage?.flush()
            for transfer in running.sorted(by: { $0.session > $1.session }).prefix(running.count - streamLimit) {
                transfer.reprioritized = true
                transfer.task.cancel()
                rateLimiter.cancel(transfer.task)
            }
        } else if playbackScheduling {
            try startPlaybackSegments()
        }
    }

    /// Like GeZi, cuts 1 MiB tails off large requests while concurrency is reduced.
    private func splitThrottledTransfers() {
        guard adaptiveConcurrency?.isReduced == true, playbackWindow == nil, probeWindow == nil else { return }
        let remaining = { (transfer: SegmentTransfer) in transfer.end - transfer.start + 1 - transfer.written }
        for transfer in active.values.filter({ !$0.reprioritized && remaining($0) > 2_097_152 })
            .sorted(by: { remaining($0) > remaining($1) }).prefix(8) {
            transfer.end -= 1_048_576
        }
    }

    private func startTransfer(_ request: URLRequest, index: Int, start: Int64, end: Int64,
                               written: Int64, poolIndex: Int?) {
        addSessions()
        let usable = min(sessions.count, connectionCount)
        var load = Array(repeating: 0, count: sessions.count)
        for transfer in active.values { load[transfer.session] += 1 }
        let session = load.indices.prefix(usable).min { load[$0] < load[$1] } ?? 0
        let task = sessions[session].dataTask(with: request)
        let transfer = SegmentTransfer(task: task, index: index, start: start, end: end,
                                       written: written, poolIndex: poolIndex)
        transfer.id = nextTransferID
        transfer.session = session
        nextTransferID += 1
        active[ObjectIdentifier(task)] = transfer
        task.resume()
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
                self.startSpeedTimer()
                try self.probeProtocol()
                if self.sharedStorage != nil {
                    if self.connectionLimit == 4 && self.adaptiveConcurrency == nil {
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
        while active.count < streamLimit {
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
            guard let (index, start, end) = selected else {
                guard splitLargestTransfer() else { return }
                continue
            }
            let poolIndex = linkIndex(for: index)
            startTransfer(try request(start: start, end: end, poolIndex: poolIndex),
                          index: index, start: start, end: end, written: 0, poolIndex: poolIndex)
        }
    }

    /// Frees the second half of the biggest unfinished range so an idle slot can take it.
    private func splitLargestTransfer() -> Bool {
        guard cloudCookies != nil, playbackWindow == nil, probeWindow == nil else { return false }
        let remaining = { (transfer: SegmentTransfer) in transfer.end - transfer.start + 1 - transfer.written }
        guard let largest = active.values.filter({ !$0.reprioritized })
            .max(by: { remaining($0) < remaining($1) }),
              remaining(largest) >= 2_097_152 else { return false }
        largest.end -= remaining(largest) / 2
        return true
    }

    private func startLegacySegments() throws {
        guard stopping == nil else { return }
        for (index, segment) in segments.enumerated() where active.count < streamLimit {
            guard !active.values.contains(where: { $0.index == index }) else { continue }
            let written = sizes[index]
            guard written < segment.end - segment.start + 1 else { continue }
            let start = segment.start + written
            let poolIndex = linkIndex(for: index)
            startTransfer(try request(start: start, end: segment.end, poolIndex: poolIndex),
                          index: index, start: start, end: segment.end, written: written, poolIndex: poolIndex)
        }
    }

    private func linkIndex(for segment: Int) -> Int? {
        guard let linkPool, !linkPool.links.isEmpty else { return nil }
        return (segment + poolOffset) % linkPool.links.count
    }

    private func cookies(for transfer: SegmentTransfer) -> CloudCookieJar? {
        transfer.poolIndex.flatMap { linkPool?.links[$0].cookies } ?? cloudCookies
    }

    private func request(start: Int64, end: Int64, poolIndex: Int?) throws -> URLRequest {
        let link = poolIndex.flatMap { linkPool?.links[$0] }
        var request = URLRequest(url: link?.url ?? requestURL, cachePolicy: .reloadIgnoringLocalCacheData)
        if let cloudCookies = link?.cookies ?? cloudCookies {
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
        let poolIndex = linkIndex(for: index)
        let request = try request(start: start, end: end, poolIndex: poolIndex)
        startTransfer(request, index: index, start: start, end: end, written: 0, poolIndex: poolIndex)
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
        speedTimer?.cancel()
        speedTimer = nil
        var finalResult = result
        if let storage = sharedStorage {
            do {
                try storage.close(flushPending: !storageFailure)
            } catch {
                finalResult = .failed("保存共写文件失败：\(error.localizedDescription)")
            }
            sharedStorage = nil
        }
        sessions.forEach { $0.finishTasksAndInvalidate() }
        protocolSession?.invalidateAndCancel()
        protocolSession = nil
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

    private func startSpeedTimer() {
        guard cloudCookies != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            self?.queue.addOperation { [weak self] in
                guard let self, !self.ended, self.stopping == nil, !self.active.isEmpty else { return }
                let limited = self.rateLimiter.isEnabled || self.playbackWindow != nil || self.probeWindow != nil
                let active = self.active.values.filter { !$0.reprioritized }
                let bytes = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0.written) })
                var changed = false
                if let target = self.adaptiveConcurrency?.sample(
                    time: ProcessInfo.processInfo.systemUptime, bytes: bytes, limited: limited,
                    streams: self.streamLimit) {
                    self.targetConnectionLimit = target
                    self.notice(target < self.connectionLimit
                        ? "整体限速，已将并发调整为 \(target)；稍后会重新评估。"
                        : "已恢复并发上限 \(target)。")
                    changed = true
                }
                // Read before `sample`, which holds exclusive access to `climber`.
                let running = active.count
                let multiplexed = self.isHTTP1 == false
                let streams = self.streamLimit
                if self.isHTTP1 != nil, self.climber?.sample(
                    time: ProcessInfo.processInfo.systemUptime, total: self.sizes.reduce(0, +),
                    active: running,
                    suspended: limited || self.adaptiveConcurrency?.isThrottled == true,
                    multiplexed: multiplexed) == true {
                    changed = true
                }
                self.tuneStreams(time: ProcessInfo.processInfo.systemUptime, limited: limited)
                if changed || streams != self.streamLimit {
                    do {
                        try self.applyConnectionLimits()
                    } catch {
                        self.storageFailure = true
                        self.stopAll(.failed("调整下载并发失败：\(error.localizedDescription)"))
                        return
                    }
                }
                self.splitThrottledTransfers()
                self.closeIdleSessions()
                // GeZi leaves HTTP/1.1 connections to the slow-connection check.
                self.retireDeadConnections(limited: limited || self.isHTTP1 == true)
                let slow = self.speedMonitor?.sample(time: ProcessInfo.processInfo.systemUptime,
                                                     bytes: self.sizes.reduce(0, +),
                                                     limited: limited) ?? false
                if slow, self.item.expected - self.sizes.reduce(0, +) > 8 * 1024 * 1024,
                   let pool = self.linkPool {
                    do {
                        try self.sharedStorage?.flush()
                    } catch {
                        self.storageFailure = true
                        self.stopAll(.failed("保存共写文件失败：\(error.localizedDescription)"))
                        return
                    }
                    self.poolOffset = (self.poolOffset + 1) % pool.links.count
                    for transfer in self.active.values where !transfer.reprioritized {
                        transfer.reprioritized = true
                        transfer.task.cancel()
                        self.rateLimiter.cancel(transfer.task)
                    }
                    return
                }
                let slowIDs = Set(self.slowConnectionMonitor.sample(
                    time: ProcessInfo.processInfo.systemUptime, bytes: bytes,
                    limited: limited))
                let slowTransfers = active.filter {
                    slowIDs.contains($0.id) && self.slowReconnects[$0.index, default: 0] < 2
                }
                guard self.adaptiveConcurrency?.isThrottled != true,
                      !slowTransfers.isEmpty else { return }
                do {
                    try self.sharedStorage?.flush()
                } catch {
                    self.storageFailure = true
                    self.stopAll(.failed("保存共写文件失败：\(error.localizedDescription)"))
                    return
                }
                for transfer in slowTransfers where self.slowReconnects[transfer.index, default: 0] < 2 {
                    self.slowReconnects[transfer.index, default: 0] += 1
                    transfer.reprioritized = true
                    transfer.task.cancel()
                    self.rateLimiter.cancel(transfer.task)
                }
            }
        }
        speedTimer = timer
        timer.resume()
    }

    private func retireDeadConnections(limited: Bool) {
        guard sessions.count > 1, !limited else {
            healthMonitor = ConnectionHealthMonitor()
            active.values.forEach { $0.healthBytes = nil }
            return
        }
        var progress: [Int: Int64] = [:]
        for transfer in active.values where !transfer.reprioritized {
            if let previous = transfer.healthBytes {
                progress[transfer.session, default: 0] += transfer.written - previous
            }
            transfer.healthBytes = transfer.written
        }
        let samples = adaptiveConcurrency?.baselineSamples ?? 0
        let rounds = max(3, Int(Double(samples).squareRoot().rounded(.up)))
        let dead = healthMonitor.sample(progress: progress, rounds: rounds)
        guard !dead.isEmpty else { return }
        do {
            try sharedStorage?.flush()
        } catch {
            storageFailure = true
            stopAll(.failed("保存共写文件失败：\(error.localizedDescription)"))
            return
        }
        // Bounded so a server that never answers cannot cause endless reconnecting.
        for index in dead where retiredSessions < sessions.count * 2 {
            retiredSessions += 1
            for transfer in active.values where transfer.session == index {
                transfer.reprioritized = true
                rateLimiter.cancel(transfer.task)
            }
            let old = sessions[index]
            sessions[index] = URLSession(configuration: old.configuration, delegate: self, delegateQueue: queue)
            old.invalidateAndCancel()
        }
    }

    private func notifyProgress() {
        let total = sizes.reduce(0, +)
        DispatchQueue.main.async { self.progress(total) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard cloudCookies != nil else { completionHandler(request); return }
        guard !usedCachedLink, let transfer = active[ObjectIdentifier(task)],
              let cloudCookies = cookies(for: transfer),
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
        safe.setValue("bytes=\(transfer.start)-\(transfer.requestedEnd)", forHTTPHeaderField: "Range")
        safe.setValue(validator, forHTTPHeaderField: "If-Range")
        completionHandler(safe)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = active[ObjectIdentifier(dataTask)] else {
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
            if let cloudCookies = cookies(for: transfer), http.statusCode == 412 {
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
                  parsed.start == transfer.start, parsed.end == transfer.requestedEnd,
                  parsed.total == item.expected,
                  http.expectedContentLength < 0 ||
                    http.expectedContentLength == transfer.requestedEnd - transfer.start + 1 else {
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
        guard let transfer = active[ObjectIdentifier(dataTask)], stopping == nil,
              !transfer.truncated else { return }
        do {
            let remaining = sharedStorage != nil
                ? transfer.requestedEnd - transfer.start + 1 - transfer.written
                : segments[transfer.index].end - segments[transfer.index].start + 1 - transfer.written
            guard Int64(data.count) <= remaining else {
                throw ParallelError.invalidFile
            }
            // Bytes past a moved `end` belong to the request that took over the tail.
            let data = sharedStorage != nil
                ? data.prefix(Int(transfer.end - transfer.start + 1 - transfer.written)) : data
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
            if transfer.end < transfer.requestedEnd, transfer.written == transfer.end - transfer.start + 1 {
                transfer.truncated = true
                rateLimiter.cancel(dataTask)
                dataTask.cancel()
                return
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
        guard let transfer = active[ObjectIdentifier(task)] else { return }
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
        active[ObjectIdentifier(task)] = nil
        if stopping == nil {
            do {
                if transfer.reprioritized || transfer.truncated {
                    if playbackScheduling { try startPlaybackSegments() }
                    else if sharedStorage != nil { try startSharedSegment(transfer.index) }
                    else { try startLegacySegments() }
                } else if let error, isRetryableConnectionError(error), recoverConnection(transfer) {
                    try startPlaybackSegments()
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
