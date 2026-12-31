import Foundation
import CFNetwork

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

struct NetworkDownloadSettings: Codable, Equatable {
    var simultaneousTasks: Int = 3
    var hddConnectionLimit: Int = 32
    var maxTotalSpeedBytesPerSecond: Int64 = 0
    var followSystemProxy: Bool = true
    var isValid: Bool {
        (1...10).contains(simultaneousTasks)
        && (8...1024).contains(hddConnectionLimit)
        && maxTotalSpeedBytesPerSecond >= 0
    }
}

struct DownloadStorageSettings: Codable, Equatable {
    var bufferMegabytes = 0
    var autoClean = true

    var isValid: Bool { [0, 64, 128, 256, 512].contains(bufferMegabytes) }
}

enum DownloadPerformanceError: LocalizedError {
    case invalidSettings
    case invalidProviderLimit

    var errorDescription: String? {
        switch self {
        case .invalidSettings: return "下载并发设置无效。"
        case .invalidProviderLimit: return "115 下载链接中的并发限制无效，未启动分片下载。"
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
