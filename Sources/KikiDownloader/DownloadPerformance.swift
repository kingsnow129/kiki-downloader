import Foundation
import CFNetwork

final class GlobalDownloadRateLimiter {
    private struct Waiter {
        let task: ObjectIdentifier
        var remaining: Double
        let completion: (Bool) -> Void
    }

    private let queue = DispatchQueue(label: "kiki.download-rate-limiter")
    private var rate: Int64 = 0
    private var tokens: Double = 0
    private var lastUpdate = ProcessInfo.processInfo.systemUptime
    private var waiters: [Waiter] = []
    private var timer: DispatchSourceTimer?

    var isEnabled: Bool { queue.sync { rate > 0 } }
    var bytesPerSecond: Int64 { queue.sync { rate } }

    func consumeIfAvailable(_ byteCount: Int) -> Bool {
        queue.sync {
            refill()
            guard rate > 0 else { return true }
            guard waiters.isEmpty, tokens >= Double(byteCount) else { return false }
            tokens -= Double(byteCount)
            return true
        }
    }

    func setRate(_ bytesPerSecond: Int64) {
        queue.sync {
            self.refill()
            let newRate = max(0, bytesPerSecond)
            guard self.rate != newRate else { return }
            self.rate = newRate
            self.tokens = min(self.tokens, Double(newRate) * 1.5)
            self.drain()
        }
    }

    func wait(for task: URLSessionTask, bytes: Int, completion: @escaping (Bool) -> Void) {
        let id = ObjectIdentifier(task)
        queue.async {
            self.waiters.append(Waiter(task: id, remaining: Double(max(0, bytes)), completion: completion))
            self.drain()
        }
    }

    func cancel(_ task: URLSessionTask) {
        let id = ObjectIdentifier(task)
        queue.async {
            let cancelled = self.waiters.filter { $0.task == id }
            self.waiters.removeAll { $0.task == id }
            cancelled.forEach { $0.completion(false) }
            self.drain()
        }
    }

    private func refill() {
        let now = ProcessInfo.processInfo.systemUptime
        tokens = min(Double(rate) * 1.5, tokens + max(0, now - lastUpdate) * Double(rate))
        lastUpdate = now
    }

    private func drain() {
        refill()
        if rate == 0 {
            let ready = waiters
            waiters.removeAll()
            ready.forEach { $0.completion(true) }
        } else if !waiters.isEmpty {
            let remainingCount = waiters.filter { $0.remaining > 0 }.count
            let share = remainingCount > 0 ? tokens / Double(remainingCount) : 0
            for index in waiters.indices {
                let amount = min(waiters[index].remaining, share)
                waiters[index].remaining -= amount
                tokens -= amount
            }
            // Retain a small burst so each callback does not suspend the task again.
            if waiters.allSatisfy({ $0.remaining <= 0 }), tokens >= Double(rate) * 0.25 {
                let ready = waiters
                waiters.removeAll()
                ready.forEach { $0.completion(true) }
            }
        }
        if waiters.isEmpty {
            timer?.cancel()
            timer = nil
        } else if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.drain() }
            self.timer = timer
            timer.resume()
        }
    }
}

enum NetworkProxy {
    static func configuration(ephemeral: Bool = true) -> URLSessionConfiguration {
        let configuration: URLSessionConfiguration = ephemeral ? .ephemeral : .default
        let follow = UserDefaults.standard.object(forKey: "kiki.followSystemProxy") as? Bool ?? true
        apply(to: configuration, followSystemProxy: follow)
        return configuration
    }

    static func apply(to configuration: URLSessionConfiguration, followSystemProxy: Bool) {
        if followSystemProxy {
            configuration.connectionProxyDictionary = nil
            return
        }
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0,
            kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0,
            kCFNetworkProxiesExceptionsList as String: ["*"]
        ]
    }
}

enum DownloadPerformanceTier: String, Codable, CaseIterable, Identifiable {
    case standard, boost, overload

    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: return "标准"
        case .boost: return "输出"
        case .overload: return "超载"
        }
    }

    var ceiling: Int {
        switch self {
        case .standard: return 512
        case .boost: return 1_024
        case .overload: return 2_048
        }
    }
}

struct DownloadPerformance: Codable, Equatable {
    var tier: DownloadPerformanceTier = .standard
    var connections: Int = 4
    var directConnections: Int?
    var providerConnections: [String: Int]?

    var isValid: Bool {
        guard (1...tier.ceiling).contains(connections) else { return false }
        if let directConnections, !(1...tier.ceiling).contains(directConnections) { return false }
        return providerConnections?.values.allSatisfy { (1...tier.ceiling).contains($0) } ?? true
    }

    func selecting(_ tier: DownloadPerformanceTier) -> DownloadPerformance {
        var result = self
        result.tier = tier
        result.connections = min(connections, tier.ceiling)
        result.directConnections = directConnections.map { min($0, tier.ceiling) }
        result.providerConnections = providerConnections?.mapValues { min($0, tier.ceiling) }
        return result
    }
}

enum DiskMediaMode: String, Codable, CaseIterable, Identifiable {
    case auto, ssd, hdd

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自动检测（推荐）"
        case .ssd: return "固态硬盘（SSD）"
        case .hdd: return "机械硬盘（HDD）"
        }
    }
}

enum DiskMediaDetector {
    struct Result {
        let physicalDisks: Set<String>?
        let isHDD: Bool
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: (time: TimeInterval, result: Result)] = [:]

    private final class ProcessOutput {
        var data = Data()
    }

    static func treatsAsHDD(_ directory: URL, mode: DiskMediaMode) -> Bool {
        switch mode {
        case .ssd: return false
        case .hdd: return true
        case .auto: break
        }
        return detect(directory, mode: mode).isHDD
    }

    static func detect(_ directory: URL, mode: DiskMediaMode) -> Result {
        let fallback = Result(physicalDisks: nil, isHDD: mode != .ssd)
        do {
            let values = try directory.resourceValues(forKeys: [.volumeIsLocalKey])
            guard values.volumeIsLocal == true else {
                NSLog("Kiki: 无法确定本地磁盘类型，使用保守的磁盘设置。")
                return fallback
            }
            var volume: AnyObject?
            try (directory as NSURL).getResourceValue(&volume, forKey: .volumeURLKey)
            guard let volumeURL = volume as? URL else {
                NSLog("Kiki: 无法确定磁盘挂载点，使用保守的磁盘设置。")
                return fallback
            }
            let volumeUUID = try volumeURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            let cacheKey = volumeUUID.map { volumeURL.path + ":" + $0 }
            if let cacheKey {
                cacheLock.lock()
                let cached = cache[cacheKey]
                cacheLock.unlock()
                if let cached, ProcessInfo.processInfo.systemUptime - cached.time < 10 {
                    return Result(physicalDisks: cached.result.physicalDisks,
                                  isHDD: mode == .auto ? cached.result.isHDD : mode == .hdd)
                }
            }
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            process.arguments = ["info", "-plist", volumeURL.path]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let result = ProcessOutput()
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                result.data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                finished.signal()
            }
            guard finished.wait(timeout: .now() + 5) == .success else {
                if process.isRunning { process.terminate() }
                NSLog("Kiki: 磁盘检测超时，使用保守的磁盘设置。")
                return fallback
            }
            let data = result.data
            guard process.terminationStatus == 0,
                  let properties = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                NSLog("Kiki: 无法识别磁盘类型，使用保守的磁盘设置。")
                return fallback
            }
            let disks = physicalDisks(in: properties)
            if disks == nil {
                NSLog("Kiki: 无法确定物理磁盘归属，将保守调度下载任务。")
            }
            guard let solidState = properties["SolidState"] as? Bool else {
                NSLog("Kiki: 无法识别磁盘类型，使用保守的磁盘设置。")
                return Result(physicalDisks: disks, isHDD: mode != .ssd)
            }
            let detected = Result(physicalDisks: disks, isHDD: !solidState)
            if let cacheKey, disks != nil {
                let now = ProcessInfo.processInfo.systemUptime
                cacheLock.lock()
                cache = cache.filter { now - $0.value.time < 10 }
                cache[cacheKey] = (now, detected)
                cacheLock.unlock()
            }
            return Result(physicalDisks: detected.physicalDisks,
                          isHDD: mode == .auto ? detected.isHDD : mode == .hdd)
        } catch {
            NSLog("Kiki: 无法识别磁盘类型，使用保守的磁盘设置：%@", error.localizedDescription)
            return fallback
        }
    }

    static func physicalDisks(in properties: [String: Any]) -> Set<String>? {
        let stores = properties["APFSPhysicalStores"] as? [[String: Any]]
        if properties["APFSPhysicalStores"] != nil && stores == nil { return nil }
        let identifiers = stores?.compactMap { $0["APFSPhysicalStore"] as? String }
            ?? ((properties["FilesystemName"] as? String) == "APFS" ? []
                : (properties["ParentWholeDisk"] as? String).map { [$0] } ?? [])
        let disks = Set(identifiers.compactMap { identifier -> String? in
            guard identifier.range(of: #"^disk[0-9]+(s[0-9]+)*$"#, options: .regularExpression) != nil else {
                return nil
            }
            let digits = identifier.dropFirst(4).prefix(while: { $0 >= "0" && $0 <= "9" })
            guard !digits.isEmpty else { return nil }
            return "disk\(digits)"
        })
        let physicalBuses = ["USB", "SATA", "NVMe", "Apple Fabric", "Thunderbolt", "FireWire"]
        guard physicalBuses.contains(properties["BusProtocol"] as? String ?? ""),
              stores == nil || stores?.count == identifiers.count,
              !identifiers.isEmpty, !disks.isEmpty,
              identifiers.allSatisfy({ identifier in
                  identifier.range(of: #"^disk[0-9]+(s[0-9]+)*$"#, options: .regularExpression) != nil
              }) else { return nil }
        return disks
    }
}

struct NetworkDownloadSettings: Codable, Equatable {
    var simultaneousTasks: Int = 3
    var hddConnectionLimit: Int = 32
    var maxTotalSpeedBytesPerSecond: Int64 = 0
    var followSystemProxy: Bool = true
    var linkPoolEnabled: Bool = false
    var linkPoolConfirmed: Bool = false

    init(simultaneousTasks: Int = 3, hddConnectionLimit: Int = 32,
         maxTotalSpeedBytesPerSecond: Int64 = 0, followSystemProxy: Bool = true,
         linkPoolEnabled: Bool = false, linkPoolConfirmed: Bool = false) {
        self.simultaneousTasks = simultaneousTasks
        self.hddConnectionLimit = hddConnectionLimit
        self.maxTotalSpeedBytesPerSecond = maxTotalSpeedBytesPerSecond
        self.followSystemProxy = followSystemProxy
        self.linkPoolEnabled = linkPoolEnabled
        self.linkPoolConfirmed = linkPoolConfirmed
    }

    enum CodingKeys: String, CodingKey {
        case simultaneousTasks, hddConnectionLimit, maxTotalSpeedBytesPerSecond,
             followSystemProxy, linkPoolEnabled, linkPoolConfirmed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        simultaneousTasks = try container.decodeIfPresent(Int.self, forKey: .simultaneousTasks) ?? 3
        hddConnectionLimit = try container.decodeIfPresent(Int.self, forKey: .hddConnectionLimit) ?? 32
        maxTotalSpeedBytesPerSecond = try container.decodeIfPresent(Int64.self, forKey: .maxTotalSpeedBytesPerSecond) ?? 0
        followSystemProxy = try container.decodeIfPresent(Bool.self, forKey: .followSystemProxy) ?? true
        linkPoolEnabled = try container.decodeIfPresent(Bool.self, forKey: .linkPoolEnabled) ?? false
        linkPoolConfirmed = try container.decodeIfPresent(Bool.self, forKey: .linkPoolConfirmed) ?? false
    }

    var isValid: Bool {
        (1...10).contains(simultaneousTasks)
        && (8...1024).contains(hddConnectionLimit)
        && maxTotalSpeedBytesPerSecond >= 0
    }
}

struct DownloadStorageSettings: Codable, Equatable {
    var bufferMegabytes = 0
    var autoClean = true
    var strictVerify = false

    init(bufferMegabytes: Int = 0, autoClean: Bool = true, strictVerify: Bool = false) {
        self.bufferMegabytes = bufferMegabytes
        self.autoClean = autoClean
        self.strictVerify = strictVerify
    }

    enum CodingKeys: String, CodingKey { case bufferMegabytes, autoClean, strictVerify }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bufferMegabytes = try container.decodeIfPresent(Int.self, forKey: .bufferMegabytes) ?? 0
        autoClean = try container.decodeIfPresent(Bool.self, forKey: .autoClean) ?? true
        strictVerify = try container.decodeIfPresent(Bool.self, forKey: .strictVerify) ?? false
    }

    var isValid: Bool { [0, 64, 128, 256, 512].contains(bufferMegabytes) }
}

enum DownloadPerformanceError: LocalizedError {
    case invalidSettings
    case invalidProviderLimit
    case diskReservationUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidSettings: return "下载并发设置无效。"
        case .invalidProviderLimit: return "115 下载链接中的并发限制无效，未启动分片下载。"
        case .diskReservationUnavailable: return "无法确认下载任务的磁盘连接预算，请重试。"
        }
    }
}

func effectiveConnectionLimit(_ requested: Int, provider: CloudProvider?, urls: [URL]) throws -> Int {
    guard requested > 0 else { throw DownloadPerformanceError.invalidSettings }
    guard provider == .pan115 else { return requested }
    var limit = requested
    for url in urls {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw DownloadPerformanceError.invalidProviderLimit
        }
        for item in components.queryItems ?? [] where item.name == "c" {
            guard let raw = item.value, let value = Int(raw), value >= 0 else {
                throw DownloadPerformanceError.invalidProviderLimit
            }
            if value > 0 { limit = min(limit, value) }
        }
    }
    return limit
}
