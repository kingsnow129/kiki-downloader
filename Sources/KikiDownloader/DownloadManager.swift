import AppKit
import Combine
import Foundation
import KikiCore

enum DownloadStatus: String, Codable {
    case queued, downloading, waitingRetry, pausing, paused, cancelling, finishing, completed, failed, cancelled

    var label: String {
        switch self {
        case .queued: return "等待下载"
        case .downloading: return "下载中"
        case .waitingRetry: return "等待重试"
        case .pausing: return "正在暂停"
        case .paused: return "已暂停"
        case .cancelling: return "正在取消"
        case .finishing: return "正在保存"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }
}

enum CloudDownloadPhase: String, Codable {
    case direct, transfer, transferRequested, transferring, copied
}

struct TaskRemovalPrompt {
    let count: Int
    let failed: Int
    let copies: Int
    let uncertain: Int
    let inspect: Bool
}

enum TaskRemovalChoice {
    case cancel, keep, delete
}

struct CloudShareDownloadState: Codable {
    let accountID: String
    let reference: CloudShareReference
    let directoryID: String
    let fileID: String
    let fileSize: Int64?
    var phase: CloudDownloadPhase = .direct
    var temporaryFolderID: String?
    var sharedTemporaryFolder: Bool?
    var transferTaskID: String?
    var copiedFileID: String?
    var cleanupError: String?
    var cleanupRequiresInspection: Bool?
    var cleanupAutomatically: Bool?

    func folderName(taskID: UUID) -> String {
        sharedTemporaryFolder == true ? "Kiki-Transit" : "Kiki-\(taskID.uuidString)"
    }
}

struct CloudDriveDownloadState: Codable {
    let accountID: String
    let fileID: String
    let fileSize: Int64?
    var provider: CloudProvider? = nil
    var directoryID: String? = nil
}

struct CloudResumeIdentity: Equatable {
    let accountID: String
    let provider: CloudProvider
    let sourceID: String
    let shareID: String?
    let copyID: String?
    let size: Int64

    init?(_ item: DownloadItem) {
        guard item.expected > 0 else { return nil }
        if let share = item.cloudShare {
            guard !share.accountID.isEmpty, !share.fileID.isEmpty, !share.reference.id.isEmpty,
                  share.fileSize == nil || share.fileSize == item.expected,
                  share.phase == .direct || (share.phase == .copied && share.copiedFileID?.isEmpty == false
                                             && share.copiedFileID != "0" && share.copiedFileID != share.fileID)
            else { return nil }
            accountID = share.accountID
            provider = share.reference.cloud
            sourceID = share.fileID
            shareID = share.reference.id
            copyID = share.copiedFileID
        } else if let drive = item.cloudDrive {
            guard !drive.accountID.isEmpty, !drive.fileID.isEmpty,
                  drive.fileSize == nil || drive.fileSize == item.expected else { return nil }
            accountID = drive.accountID
            provider = drive.provider ?? .quark
            sourceID = drive.fileID
            shareID = nil
            copyID = nil
        } else {
            return nil
        }
        size = item.expected
    }
}

struct DownloadItem: Identifiable, Codable {
    let id: UUID
    var url: URL
    let directory: URL
    var name: String
    var status: DownloadStatus = .downloading
    var received: Int64 = 0
    var expected: Int64 = 0
    var error: String?
    var destination: URL?
    var validator: String?
    var validatorURL: URL?
    var checkpointValidator: String?
    var providerConnectionLimit: Int?
    var segments: [DownloadSegment]?
    var parallelDisabled: Bool?
    var sharedStorage: Bool?
    var recoverMissingCopyOnStart: Bool?
    var notice: String?
    var spaceNotice: String?
    var retryNotice: String?
    var retryNotBefore: Date?
    var linkPoolEnabled: Bool?
    var contentHashes: [ContentHash]?
    var verificationPending: Bool?
    var cloudShare: CloudShareDownloadState?
    var cloudDrive: CloudDriveDownloadState?

    var isCloudTask: Bool { cloudShare != nil || cloudDrive != nil }
    var cloud: CloudProvider { cloudShare?.reference.cloud ?? cloudDrive?.provider ?? .quark }
    var canResumeFailed: Bool {
        status == .failed && ((cloudShare?.phase == .copied && cloudShare?.copiedFileID != nil)
            || (isCloudTask && sharedStorage == true && segments != nil && validator != nil))
    }

    var partialURL: URL {
        directory.appendingPathComponent(".kiki-\(id.uuidString).part")
    }

    func segmentURL(_ index: Int) -> URL {
        directory.appendingPathComponent(".kiki-\(id.uuidString)-\(index).part")
    }

    var checkpointURL: URL {
        directory.appendingPathComponent(".kiki-\(id.uuidString).checkpoint")
    }
}

private enum TransferNextAction {
    case single, parallel
}

private struct CloudPlaybackPromotion {
    let offset: Int64
    let probeEnd: Int64?
    let responseURL: URL
}

private enum CloudLinkPoolSource {
    case stored(fileID: String, directoryID: String?)
    case direct(CloudShareSource)

    func fetch(using client: any CloudDownloadService) async throws -> (URL, CloudScopedDownloadCookie?) {
        let url: URL
        switch self {
        case .stored(let fileID, let directoryID):
            url = try await client.storedLink(fileID: fileID, directoryID: directoryID)
        case .direct(let source):
            url = try await client.directLink(source: source)
        }
        return (url, try await client.downloadCookie(for: url))
    }
}

private final class Transfer {
    let task: URLSessionDataTask
    let partialURL: URL
    let offset: Int64
    let hadPartial: Bool
    let validator: String?
    let isProbe: Bool
    let cloudCookies: CloudCookieJar?
    let usedAlternateLink: Bool
    let usedCachedLink: Bool
    var file: FileHandle?
    var received: Int64
    var expected: Int64 = 0
    var failure: Error?
    var remoteFailure = false
    var status412 = false
    var cachedLinkExpired = false
    var sessionRefreshURL: URL?
    var alreadyComplete = false
    var nextAction: TransferNextAction?
    var lastSync: Int64
    var lastUpdate = Date.distantPast
    var playbackProbeAttempted = false
    var playbackPromotion: CloudPlaybackPromotion?
    var providerConnectionLimit = Int.max
    var pendingRateCallbacks = 0
    var deferredCompletion: (URLSession, URLSessionTask, Error?)?

    init(task: URLSessionDataTask, partialURL: URL, offset: Int64, hadPartial: Bool,
         validator: String?, isProbe: Bool, cloudCookies: CloudCookieJar?, usedAlternateLink: Bool,
         usedCachedLink: Bool) {
        self.task = task
        self.partialURL = partialURL
        self.offset = offset
        self.hadPartial = hadPartial
        self.validator = validator
        self.isProbe = isProbe
        self.cloudCookies = cloudCookies
        self.usedAlternateLink = usedAlternateLink
        self.usedCachedLink = usedCachedLink
        self.received = offset
        self.lastSync = offset
    }
}

func shareRedirectRequest(_ request: URLRequest, cookies: CloudCookieJar?) -> URLRequest? {
    guard let url = request.url, url.scheme?.lowercased() == "https",
          url.host != nil, url.user == nil, url.password == nil else { return nil }
    var safeRequest = request
    safeRequest.httpShouldHandleCookies = false
    safeRequest.setValue(cookies?.header(for: url), forHTTPHeaderField: "Cookie")
    safeRequest.setValue(nil, forHTTPHeaderField: "Authorization")
    let provider = cookies?.provider ?? .quark
    safeRequest.setValue(provider.userAgent, forHTTPHeaderField: "User-Agent")
    safeRequest.setValue(provider.referer, forHTTPHeaderField: "Referer")
    return safeRequest
}

func requestCookieNames(_ request: URLRequest) -> Set<String> {
    let header = request.value(forHTTPHeaderField: "Cookie") ?? ""
    return Set(header.split(separator: ";").compactMap { part -> String? in
        guard let separator = part.firstIndex(of: "=") else { return nil }
        return part[..<separator].trimmingCharacters(in: .whitespaces)
    })
}

func shareDownload412Message(responseURL: URL?, request: URLRequest?, provider: CloudProvider = .quark) -> String {
    let host = responseURL?.host?.lowercased()
    let domain: String
    if let host {
        domain = host == provider.domain || host.hasSuffix("." + provider.domain) ? "\(provider.title)域名" : "其他域名"
    } else {
        domain = "未知"
    }
    let cookieStatus: String
    let pusStatus: String
    let puusStatus: String
    if let request {
        let header = request.value(forHTTPHeaderField: "Cookie") ?? ""
        cookieStatus = header.isEmpty ? "无" : "有"
        let names = requestCookieNames(request)
        pusStatus = names.contains("__pus") ? "有" : "无"
        puusStatus = names.contains("__puus") ? "有" : "无"
    } else {
        cookieStatus = "未知"
        pusStatus = "未知"
        puusStatus = "未知"
    }
    return "服务器返回 HTTP 412，文件未保存。诊断：\(domain)，请求 Cookie：\(cookieStatus)，__pus：\(pusStatus)，__puus：\(puusStatus)。"
}

final class DownloadManager: NSObject, ObservableObject {
    private static let sharedCleanupWaiting = "共享中转副本可能仍被其他任务使用，已保留；相关任务结束后可重试清理。"
    private static let cloudConnectionBudget = 2_048
    @Published private(set) var items: [DownloadItem] = []
    @Published var directory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    @Published var input = ""
    @Published var inputError: String?
    @Published private(set) var storageError: String?
    @Published private(set) var directoryError: String?
    @Published private(set) var performance = DownloadPerformance()
    @Published private(set) var performanceError: String?
    @Published private(set) var diskMedia = DiskMediaMode.auto
    @Published private(set) var networkSettings = NetworkDownloadSettings()
    @Published private(set) var downloadStorageSettings = DownloadStorageSettings()
    @Published private(set) var downloadStorageSettingsError: String?
    @Published private(set) var isPreparingToQuit = false

    private let stateDirectory: URL
    private let writeBufferBudget = WriteBufferBudget(megabytes: 0)
    private let rateLimiter = GlobalDownloadRateLimiter()
    private var storageAvailable = true
    private var transfers: [UUID: Transfer] = [:]
    private var parallelTransfers: [UUID: (token: UUID, transfer: ParallelTransfer)] = [:]
    private var verifications: [UUID: Task<IntegrityVerificationResult, Error>] = [:]
    private var linkPools: [UUID: VerifiedCloudLinkPool] = [:]
    private var linkPoolNotices: [UUID: String] = [:]
    private var cloudPlaybackProbes: [UUID: (token: UUID, probe: CloudPlaybackProbe)] = [:]
    private var sharePreparations: [UUID: Task<Void, Never>] = [:]
    @Published private var shareCleanups: [UUID: Task<Void, Never>] = [:]
    private var shareSessionRefreshes: [String: Task<CloudAccount, Error>] = [:]
    private var sharedFolderOwners: [String: UUID] = [:]
    private var retryTimers: [UUID: DispatchWorkItem] = [:]
    private var retryCounts: [UUID: Int] = [:]
    private var cloudLinkRefreshes: [UUID: Int] = [:]
    private var queueDrainScheduled = false
    private struct DiskReservation {
        let media: DiskMediaDetector.Result
        let connectionLimit: Int?
        let provider: CloudProvider?
        let providerConnections: Int
    }
    private static let diskDetectionQueue = DispatchQueue(label: "kiki.disk-detection", qos: .utility)
    private var diskDetectionGeneration = 0
    private var pendingDiskDetections: [UUID: Int] = [:]
    private var queuedDiskMedia: [UUID: DiskMediaDetector.Result] = [:]
    private var diskReservations: [UUID: DiskReservation] = [:]
    var detectDiskMedia: (URL, DiskMediaMode) -> DiskMediaDetector.Result = DiskMediaDetector.detect
    var retryDelay: TimeInterval = 180
    var rateLimitBaseDelay: TimeInterval = 180
    var downloadSessionConfiguration: () -> URLSessionConfiguration = {
        NetworkProxy.configuration(ephemeral: false)
    }
    var cloudAccountLookup: (@MainActor (String) -> CloudAccount?)?
    var selectedCloudAccount: (@MainActor (CloudProvider) -> CloudAccount?)?
    var cloudServiceFactory: (CloudAccount) throws -> any CloudDownloadService = {
        try CloudProviders.service(account: $0)
    }
    var shareSessionConfiguration: () -> URLSessionConfiguration = {
        NetworkProxy.configuration()
    }
    var availableDiskSpace: (URL) throws -> Int64 = { directory in
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let free = attributes[.systemFreeSize] as? NSNumber, free.int64Value >= 0 else {
            throw DownloadFailure.unknownDiskSpace
        }
        return free.int64Value
    }
    private var terminationCompletion: ((String?) -> Void)?
    private var terminationError: String?
    private var session: URLSession?
    private var shareSession: URLSession?

    private func transferSession(cloud: Bool) -> URLSession {
        if let existing = cloud ? shareSession : session { return existing }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let configuration = cloud ? shareSessionConfiguration() : downloadSessionConfiguration()
        if cloud {
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
        }
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        if cloud {
            created.sessionDescription = "quark-share"
            shareSession = created
        } else {
            session = created
        }
        return created
    }

    init(stateDirectory: URL? = nil) {
        self.stateDirectory = stateDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("KikiDownloader", isDirectory: true)
        super.init()
        load()
        loadDirectory()
        loadPerformance()
        loadDiskMedia()
        loadNetworkSettings()
        loadDownloadStorageSettings()
    }

    func add(_ input: String) -> Bool {
        guard !isPreparingToQuit else {
            inputError = "正在保存下载进度，请稍候。"
            return false
        }

        guard storageAvailable else {
            inputError = "任务存储不可用，请先解决上方的存储错误。"
            return false
        }
        do {
            let url = try DownloadUtilities.parseURL(input)
            let id = UUID()
            let item = DownloadItem(id: id, url: url, directory: directory,
                                    name: DownloadUtilities.safeFilename(url.lastPathComponent), status: .queued)
            items.insert(item, at: 0)
            do {
                try persist()
            } catch {
                items.removeFirst()
                throw error
            }
            inputError = nil
            drainDownloadQueue()
            return true
        } catch {
            inputError = error.localizedDescription
            return false
        }
    }

    func addShare(_ reference: CloudShareReference, entry: CloudFileEntry,
                  directoryID: String, accountID: String) -> Bool {
        addShares(reference, files: [CloudDownloadCandidate(entry: entry, directoryID: directoryID,
                                                                  subdirectories: [])],
                  accountID: accountID)
    }

    func addShares(_ reference: CloudShareReference, files: [CloudDownloadCandidate],
                   accountID: String) -> Bool {
        addQuarkFiles(files, accountID: accountID, reference: reference)
    }

    func addDriveFiles(_ files: [CloudDownloadCandidate], accountID: String,
                       provider: CloudProvider = .quark) -> Bool {
        addQuarkFiles(files, accountID: accountID, reference: nil, provider: provider)
    }

    private func addQuarkFiles(_ files: [CloudDownloadCandidate], accountID: String,
                               reference: CloudShareReference?, provider: CloudProvider = .quark) -> Bool {
        guard !isPreparingToQuit, storageAvailable else {
            inputError = "任务存储不可用或应用正在退出，请稍后重试。"
            return false
        }
        guard !files.isEmpty,
              files.allSatisfy({ !$0.entry.isDirectory && !$0.entry.id.isEmpty
                  && !$0.directoryID.isEmpty && ($0.entry.size.map({ $0 >= 0 }) ?? true) }),
              !accountID.isEmpty,
              let url = URL(string: reference?.url ?? "https://\(provider.webHost)/") else {
            inputError = "无法添加此网盘文件。"
            return false
        }
        do {
            var newItems: [DownloadItem] = []
            for file in files {
                var target = directory
                for component in file.subdirectories {
                    target.appendPathComponent(DownloadUtilities.safeFilename(component), isDirectory: true)
                    if FileManager.default.fileExists(atPath: target.path) {
                        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
                        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                            throw CloudError.requestFailed("保存路径不是文件夹：\(target.path)")
                        }
                    } else {
                        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                    }
                }
                var item = DownloadItem(id: UUID(), url: url, directory: target,
                                        name: DownloadUtilities.safeFilename(file.entry.name), status: .queued)
                item.contentHashes = file.entry.contentHashes.isEmpty ? nil : file.entry.contentHashes
                item.parallelDisabled = true
                if let reference {
                    var state = CloudShareDownloadState(accountID: accountID, reference: reference,
                                                        directoryID: file.directoryID, fileID: file.entry.id,
                                                        fileSize: file.entry.size)
                    if [.aliyun, .xunlei, .pikpak, .tianyi].contains(reference.cloud) {
                        state.phase = .transfer
                    }
                    item.cloudShare = state
                } else {
                    item.cloudDrive = CloudDriveDownloadState(accountID: accountID, fileID: file.entry.id,
                                                              fileSize: file.entry.size,
                                                              provider: provider == .quark ? nil : provider,
                                                              directoryID: file.directoryID)
                }
                newItems.append(item)
            }
            items.insert(contentsOf: newItems, at: 0)
            do {
                try persist()
            } catch {
                items.removeFirst(newItems.count)
                throw error
            }
            inputError = nil
            drainDownloadQueue()
            return true
        } catch {
            inputError = "无法保存任务：\(error.localizedDescription)"
            return false
        }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try setDirectory(url)
            } catch {
                directoryError = "无法保存下载位置：\(error.localizedDescription)"
            }
        }
    }

    func openDirectory() {
        guard NSWorkspace.shared.open(directory) else {
            directoryError = "无法在 Finder 中打开下载目录，请检查目录是否存在及访问权限。"
            return
        }
        directoryError = nil
    }

    func setDirectory(_ url: URL) throws {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let data = try JSONEncoder().encode(url)
        try data.write(to: directorySettingsURL, options: .atomic)
        directory = url
        directoryError = nil
    }

    private var directorySettingsURL: URL { stateDirectory.appendingPathComponent("download-directory.json") }
    private var performanceSettingsURL: URL { stateDirectory.appendingPathComponent("download-performance.json") }
    private var diskMediaSettingsURL: URL { stateDirectory.appendingPathComponent("disk-media.json") }
    private var networkSettingsURL: URL { stateDirectory.appendingPathComponent("network-download-settings.json") }
    private var downloadStorageSettingsURL: URL { stateDirectory.appendingPathComponent("download-storage-settings.json") }

    func setDownloadStorageSettings(_ value: DownloadStorageSettings) {
        do {
            guard value.isValid else { throw DownloadPerformanceError.invalidSettings }
            try JSONEncoder().encode(value).write(to: downloadStorageSettingsURL, options: .atomic)
            downloadStorageSettings = value
            writeBufferBudget.setLimit(megabytes: value.bufferMegabytes)
            downloadStorageSettingsError = nil
        } catch {
            downloadStorageSettingsError = "无法保存存储设置：\(error.localizedDescription)"
        }
    }

    private func loadDownloadStorageSettings() {
        guard FileManager.default.fileExists(atPath: downloadStorageSettingsURL.path) else { return }
        do {
            let value = try JSONDecoder().decode(DownloadStorageSettings.self,
                                                 from: Data(contentsOf: downloadStorageSettingsURL))
            guard value.isValid else { throw DownloadPerformanceError.invalidSettings }
            downloadStorageSettings = value
            writeBufferBudget.setLimit(megabytes: value.bufferMegabytes)
        } catch {
            downloadStorageSettings.autoClean = false
            downloadStorageSettingsError = "无法读取存储设置：\(error.localizedDescription)。已暂停自动清理，请检查设置。"
        }
    }

    func connectionLimit(for provider: CloudProvider?) -> Int {
        if let provider {
            return performance.providerConnections?[provider.rawValue]
                ?? performance.connections
        }
        return performance.directConnections ?? performance.connections
    }

    func setConnectionLimit(_ limit: Int, for provider: CloudProvider?) {
        guard limit >= 1, limit <= performance.tier.ceiling else { return }
        var value = performance
        if let provider {
            var providers = value.providerConnections ?? [:]
            providers[provider.rawValue] = limit
            value.providerConnections = providers
        } else {
            value.directConnections = limit
        }
        setPerformance(value)
    }

    func setPerformance(_ value: DownloadPerformance) {
        do {
            guard value.isValid else { throw DownloadPerformanceError.invalidSettings }
            try JSONEncoder().encode(value).write(to: performanceSettingsURL, options: .atomic)
            performance = value
            performanceError = nil
        } catch {
            performanceError = "无法保存下载并发设置：\(error.localizedDescription)"
        }
    }

    private func loadPerformance() {
        guard FileManager.default.fileExists(atPath: performanceSettingsURL.path) else { return }
        do {
            let value = try JSONDecoder().decode(DownloadPerformance.self, from: Data(contentsOf: performanceSettingsURL))
            guard value.isValid else { throw DownloadPerformanceError.invalidSettings }
            performance = value
        } catch {
            performanceError = "无法读取下载并发设置：\(error.localizedDescription)。已使用默认设置。"
        }
    }

    func setDiskMedia(_ mode: DiskMediaMode) {
        do {
            try JSONEncoder().encode(mode).write(to: diskMediaSettingsURL, options: .atomic)
            diskMedia = mode
            UserDefaults.standard.set(mode.rawValue, forKey: "kiki.diskMedia")
            performanceError = nil
            invalidateQueuedDiskMedia()
            drainDownloadQueue()
        } catch {
            performanceError = "无法保存磁盘类型设置：\(error.localizedDescription)"
        }
    }

    private func loadDiskMedia() {
        guard FileManager.default.fileExists(atPath: diskMediaSettingsURL.path) else {
            diskMedia = .auto
            UserDefaults.standard.removeObject(forKey: "kiki.diskMedia")
            return
        }
        do {
            diskMedia = try JSONDecoder().decode(DiskMediaMode.self,
                                                from: Data(contentsOf: diskMediaSettingsURL))
            UserDefaults.standard.set(diskMedia.rawValue, forKey: "kiki.diskMedia")
        } catch {
            diskMedia = .auto
            UserDefaults.standard.removeObject(forKey: "kiki.diskMedia")
        }
    }

    func setNetworkSettings(_ value: NetworkDownloadSettings) {
        do {
            guard value.isValid else { throw DownloadPerformanceError.invalidSettings }
            try JSONEncoder().encode(value).write(to: networkSettingsURL, options: .atomic)
            let proxyChanged = networkSettings.followSystemProxy != value.followSystemProxy
            networkSettings = value
            rateLimiter.setRate(value.maxTotalSpeedBytesPerSecond)
            writeBufferBudget.setPlannedTasks(value.simultaneousTasks)
            UserDefaults.standard.set(value.followSystemProxy, forKey: "kiki.followSystemProxy")
            if proxyChanged {
                session?.finishTasksAndInvalidate()
                shareSession?.finishTasksAndInvalidate()
                session = nil
                shareSession = nil
            }
            performanceError = nil
            drainDownloadQueue()
        } catch {
            performanceError = "无法保存网络下载设置：\(error.localizedDescription)"
        }
    }

    private func loadNetworkSettings() {
        guard FileManager.default.fileExists(atPath: networkSettingsURL.path) else {
            UserDefaults.standard.set(networkSettings.followSystemProxy, forKey: "kiki.followSystemProxy")
            rateLimiter.setRate(networkSettings.maxTotalSpeedBytesPerSecond)
            return
        }
        do {
            let value = try JSONDecoder().decode(NetworkDownloadSettings.self,
                                                 from: Data(contentsOf: networkSettingsURL))
            guard value.isValid else { throw DownloadPerformanceError.invalidSettings }
            networkSettings = value
            writeBufferBudget.setPlannedTasks(value.simultaneousTasks)
            UserDefaults.standard.set(value.followSystemProxy, forKey: "kiki.followSystemProxy")
            rateLimiter.setRate(value.maxTotalSpeedBytesPerSecond)
        } catch {
            networkSettings = NetworkDownloadSettings()
            UserDefaults.standard.set(networkSettings.followSystemProxy, forKey: "kiki.followSystemProxy")
            rateLimiter.setRate(networkSettings.maxTotalSpeedBytesPerSecond)
        }
    }

    private func loadDirectory() {
        guard FileManager.default.fileExists(atPath: directorySettingsURL.path) else { return }
        do {
            let data = try Data(contentsOf: directorySettingsURL)
            let saved = try JSONDecoder().decode(URL.self, from: data)
            guard saved.isFileURL, saved.path.hasPrefix("/") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            directory = saved
        } catch {
            directoryError = "无法读取下载位置设置：\(error.localizedDescription)。已使用默认下载位置，请重新选择。"
        }
    }

    func pause(_ id: UUID) {
        guard let index = index(for: id) else { return }
        cancelPlaybackPriority(id)
        if items[index].status == .finishing, let verification = verifications[id] {
            items[index].status = .pausing
            verification.cancel()
            _ = saveOrReport()
            return
        }
        if items[index].status == .queued {
            items[index].status = .paused
            _ = saveOrReport()
            return
        }
        if items[index].status == .waitingRetry {
            retryTimers.removeValue(forKey: id)?.cancel()
            retryCounts[id] = nil
            items[index].status = .paused
            items[index].retryNotice = items[index].retryNotBefore.map(cooldownNotice)
            _ = saveOrReport()
            return
        }
        guard items[index].status == .downloading else { return }
        items[index].status = .pausing
        if let transfer = transfers[id] {
            transfer.task.cancel()
            rateLimiter.cancel(transfer.task)
        } else if let parallel = parallelTransfers[id] {
            parallel.transfer.pause()
        } else if sharePreparations[id] != nil {
            if items[index].cloudShare?.phase != .transferRequested {
                sharePreparations[id]?.cancel()
            }
            _ = saveOrReport()
        } else {
            items[index].status = .failed
            items[index].error = "下载任务状态异常，无法暂停。"
            _ = saveOrReport()
        }
    }

    func resume(_ id: UUID) {
        guard !isPreparingToQuit, let index = index(for: id),
              items[index].status == .paused || items[index].canResumeFailed else { return }
        retryCounts[id] = nil
        cloudLinkRefreshes[id] = nil
        if let deadline = items[index].retryNotBefore, deadline > Date() {
            items[index].status = .waitingRetry
            items[index].retryNotice = cooldownNotice(deadline)
            guard saveOrReport() else { items[index].status = .paused; return }
            enqueueRetry(id, after: deadline.timeIntervalSinceNow)
            return
        }
        items[index].status = .queued
        items[index].error = nil
        items[index].retryNotice = nil
        items[index].retryNotBefore = nil
        guard saveOrReport() else {
            items[index].status = .paused
            return
        }
        drainDownloadQueue()
    }

    @MainActor
    func retry(_ id: UUID) {
        guard !isPreparingToQuit, shareCleanups[id] == nil, let index = index(for: id),
              items[index].status == .failed || items[index].status == .cancelled else { return }
        if let deadline = items[index].retryNotBefore, deadline > Date() {
            items[index].retryNotice = cooldownNotice(deadline)
            _ = saveOrReport()
            return
        }
        do {
            retryCounts[id] = nil
            cloudLinkRefreshes[id] = nil
            items[index].retryNotBefore = nil
            try removePartial(items[index].partialURL)
            try removeSegments(items[index])
            try removePartial(items[index].checkpointURL)
            if items[index].cloudDrive == nil, let share = items[index].cloudShare,
               share.phase == .direct || share.phase == .transfer,
               share.transferTaskID == nil, share.copiedFileID == nil,
               share.cleanupRequiresInspection != true, share.cleanupError == nil,
               let account = selectedCloudAccount?(share.reference.cloud),
               account.cloud == share.reference.cloud, account.id != share.accountID {
                guard let url = URL(string: share.reference.url) else { throw CloudError.invalidResponse }
                // Temporary folders and download links belong to the previous account.
                items[index].url = url
                items[index].cloudShare = CloudShareDownloadState(
                    accountID: account.id, reference: share.reference, directoryID: share.directoryID,
                    fileID: share.fileID, fileSize: share.fileSize, phase: share.phase
                )
                items[index].contentHashes = nil
            }
            items[index].status = .queued
            items[index].received = 0
            items[index].expected = 0
            items[index].error = nil
            items[index].validator = nil
            items[index].validatorURL = nil
            items[index].checkpointValidator = nil
            items[index].destination = nil
            items[index].segments = nil
            items[index].parallelDisabled = items[index].isCloudTask ? true : nil
            items[index].sharedStorage = nil
            items[index].notice = nil
            items[index].verificationPending = nil
            items[index].spaceNotice = nil
            items[index].retryNotice = nil
            items[index].recoverMissingCopyOnStart = items[index].cloudDrive == nil
                && items[index].cloudShare?.reference.cloud == .xunlei
                && items[index].cloudShare?.phase == .copied ? true : nil
            guard saveOrReport() else {
                items[index].status = .failed
                return
            }
            drainDownloadQueue()
        } catch {
            items[index].status = .failed
            items[index].error = "无法清理未完成文件：\(error.localizedDescription)"
            _ = saveOrReport()
        }
    }

    func cancel(_ id: UUID) {
        guard let index = index(for: id) else { return }
        cancelPlaybackPriority(id)
        if items[index].status == .finishing, let verification = verifications[id] {
            items[index].status = .cancelling
            verification.cancel()
            _ = saveOrReport()
        } else if items[index].status == .downloading, let transfer = transfers[id] {
            items[index].status = .cancelling
            transfer.task.cancel()
            rateLimiter.cancel(transfer.task)
        } else if items[index].status == .downloading, let parallel = parallelTransfers[id] {
            items[index].status = .cancelling
            parallel.transfer.cancel()
        } else if items[index].status == .downloading, sharePreparations[id] != nil {
            items[index].status = .cancelling
            if items[index].cloudShare?.phase != .transferRequested {
                sharePreparations[id]?.cancel()
            }
            _ = saveOrReport()
        } else if items[index].status == .waitingRetry {
            retryTimers.removeValue(forKey: id)?.cancel()
            retryCounts[id] = nil
            finishCancellation(id)
        } else if items[index].status == .paused || items[index].status == .queued {
            finishCancellation(id)
        }
    }

    func reveal(_ id: UUID) {
        guard let index = index(for: id), let destination = items[index].destination else { return }
        NSWorkspace.shared.activateFileViewerSelecting([destination])
    }

    func clearCompleted() {
        guard !isPreparingToQuit, canClearCompleted else { return }
        removeRecords { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
    }

    func isCleaningCopy(_ id: UUID) -> Bool { shareCleanups[id] != nil }

    func removeStoppedTasks(_ ids: Set<UUID>, confirm: (TaskRemovalPrompt) -> TaskRemovalChoice) {
        guard !isPreparingToQuit else { return }
        let selected = items.filter {
            ids.contains($0.id) && ($0.status == .failed || $0.status == .cancelled) && !isCleaningCopy($0.id)
        }
        guard !selected.isEmpty else { return }
        var copies = Set<UUID>()
        var uncertain = Set<UUID>()
        for item in selected {
            guard let share = item.cloudShare else { continue }
            if item.cloudDrive == nil, share.phase == .copied,
               let copy = share.copiedFileID, let folder = share.temporaryFolderID,
               !["", "0", "root", share.fileID, folder].contains(copy),
               !["", "0", "root"].contains(folder), !share.fileID.isEmpty {
                copies.insert(item.id)
            } else if share.copiedFileID != nil || share.transferTaskID != nil ||
                        [.transferRequested, .transferring, .copied].contains(share.phase) {
                uncertain.insert(item.id)
            }
        }
        let failed = selected.filter { $0.status == .failed }
        var choice = TaskRemovalChoice.keep
        if !failed.isEmpty || !copies.isEmpty || !uncertain.isEmpty {
            choice = confirm(TaskRemovalPrompt(
                count: selected.count, failed: failed.count, copies: copies.count, uncertain: uncertain.count,
                inspect: selected.contains { $0.cloudShare?.cleanupRequiresInspection == true }
            ))
            guard choice != .cancel, !isPreparingToQuit else { return }
        }
        var remove = Set(selected.map(\.id))
        if choice == .delete { remove.subtract(uncertain) }
        for item in failed where remove.contains(item.id) {
            guard let index = index(for: item.id), items[index].status == .failed,
                  !isCleaningCopy(item.id) else { continue }
            clearUnfinishedDownload(at: index)
        }
        if !failed.isEmpty, !saveOrReport() { return }
        if choice == .delete {
            remove.subtract(copies)
            for id in copies { startShareCleanup(id, removeCancelledRecord: true) }
        }
        if !remove.isEmpty {
            removeRecords { remove.contains($0.id) && $0.status == .cancelled && !isCleaningCopy($0.id) }
        }
    }

    private func removeRecords(where shouldRemove: (DownloadItem) -> Bool) {
        let previous = items
        items.removeAll(where: shouldRemove)
        do {
            try persist()
            storageError = nil
        } catch {
            items = previous
            storageError = "无法移除任务记录：\(error.localizedDescription)。任务记录未更改。"
        }
    }

    var canClearCompleted: Bool {
        items.contains { $0.status == .completed && $0.cloudShare?.copiedFileID == nil }
    }

    var hasActiveTransfers: Bool {
        !transfers.isEmpty || !parallelTransfers.isEmpty || !sharePreparations.isEmpty
            || !shareCleanups.isEmpty || !retryTimers.isEmpty || !verifications.isEmpty
    }

    func pauseForTermination(completion: @escaping (String?) -> Void) {
        guard terminationCompletion == nil else {
            completion("正在保存下载进度，请稍候。")
            return
        }
        isPreparingToQuit = true
        terminationError = nil
        terminationCompletion = completion
        let active = items.filter {
            $0.status == .downloading || $0.status == .waitingRetry || $0.status == .queued
                || ($0.status == .finishing && verifications[$0.id] != nil)
        }.map(\.id)
        for id in active { pause(id) }
        finishTerminationIfReady()
    }

    private func finishTerminationIfReady() {
        guard transfers.isEmpty, parallelTransfers.isEmpty, sharePreparations.isEmpty, shareCleanups.isEmpty,
              verifications.isEmpty,
              let completion = terminationCompletion else { return }
        var error = terminationError
        if !saveOrReport() {
            error = storageError ?? "无法保存任务记录。"
        }
        terminationCompletion = nil
        if error != nil { isPreparingToQuit = false }
        completion(error)
    }

    private var stateURL: URL { stateDirectory.appendingPathComponent("tasks.json") }

    private func load() {
        do {
            try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard FileManager.default.fileExists(atPath: stateURL.path) else { return }
            let data = try Data(contentsOf: stateURL)
            items = try JSONDecoder().decode([DownloadItem].self, from: data)
            for index in items.indices {
                switch items[index].status {
                case .waitingRetry:
                    items[index].status = .paused
                    items[index].retryNotice = "应用已重新启动，请点击继续以重试。"
                    restoreProgress(at: index)
                case .queued, .downloading, .pausing, .paused:
                    items[index].status = .paused
                    restoreProgress(at: index)
                case .cancelling:
                    items[index].status = .paused
                    items[index].error = "上次取消未完成，请再次取消或继续。"
                    restoreProgress(at: index)
                case .finishing:
                    if let destination = items[index].destination,
                       FileManager.default.fileExists(atPath: destination.path),
                       !FileManager.default.fileExists(atPath: items[index].partialURL.path) {
                        items[index].status = .completed
                        items[index].name = destination.lastPathComponent
                        do {
                            try removeSegments(items[index])
                            try removePartial(items[index].checkpointURL)
                            items[index].segments = nil
                            items[index].sharedStorage = nil
                        } catch {
                            items[index].error = "下载完成，但无法清理分片：\(error.localizedDescription)"
                        }
                    } else {
                        items[index].status = .paused
                        items[index].destination = nil
                        restoreProgress(at: index)
                    }
                case .completed, .failed, .cancelled:
                    break
                }
            }
            try persist()
        } catch {
            storageAvailable = false
            storageError = "无法读取或保存任务记录：\(error.localizedDescription)。请保留任务文件并检查存储权限。"
        }
    }

    private func persist() throws {
        guard storageAvailable else { throw DownloadFailure.storageUnavailable }
        let data = try JSONEncoder().encode(items)
        try data.write(to: stateURL, options: .atomic)
    }

    @discardableResult
    private func saveOrReport() -> Bool {
        do {
            try persist()
            storageError = nil
            scheduleQueueDrain()
            return true
        } catch {
            storageError = "无法保存任务记录：\(error.localizedDescription)。退出后部分任务可能无法恢复。"
            return false
        }
    }

    private func scheduleQueueDrain() {
        guard !queueDrainScheduled, !isPreparingToQuit,
              items.contains(where: { $0.status == .queued }) else { return }
        queueDrainScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queueDrainScheduled = false
            self.drainDownloadQueue()
        }
    }

    private func drainDownloadQueue() {
        guard !isPreparingToQuit, storageAvailable else { return }
        let active = items.filter { [.downloading, .pausing, .cancelling, .finishing].contains($0.status) }
        let activeIDs = Set(active.map(\.id))
        if diskReservations.keys.contains(where: { !activeIDs.contains($0) }) {
            diskReservations = diskReservations.filter { activeIDs.contains($0.key) }
            invalidateQueuedDiskMedia()
        }
        while items.filter({ [.downloading, .pausing, .cancelling, .finishing].contains($0.status) }).count
                < networkSettings.simultaneousTasks {
            for item in items.reversed() where item.status == .queued
                && queuedDiskMedia[item.id] == nil && pendingDiskDetections[item.id] == nil {
                let id = item.id
                let directory = item.directory
                let mode = diskMedia
                let generation = diskDetectionGeneration
                let detect = detectDiskMedia
                pendingDiskDetections[id] = generation
                Self.diskDetectionQueue.async { [weak self] in
                    let media = detect(directory, mode)
                    DispatchQueue.main.async {
                        guard let self, self.pendingDiskDetections[id] == generation else { return }
                        self.pendingDiskDetections[id] = nil
                        guard self.diskDetectionGeneration == generation,
                              self.items.contains(where: { $0.id == id && $0.status == .queued }) else { return }
                        self.queuedDiskMedia[id] = media
                        self.drainDownloadQueue()
                    }
                }
            }
            guard let index = items.indices.reversed().first(where: { index in
                guard items[index].status == .queued, let media = queuedDiskMedia[items[index].id] else {
                    return false
                }
                if items[index].isCloudTask {
                    let provider = items[index].cloud
                    let reserved = diskReservations.values.filter { $0.provider == provider }
                        .reduce(0) { $0 + $1.providerConnections }
                    guard reserved < Self.cloudConnectionBudget else { return false }
                }
                return !diskReservations.values.contains { reservation in
                    guard media.isHDD || reservation.media.isHDD else { return false }
                    // Unknown devices may overlap any active mechanical disk.
                    guard let left = media.physicalDisks, let right = reservation.media.physicalDisks else {
                        return true
                    }
                    return !left.isDisjoint(with: right)
                }
            }), let media = queuedDiskMedia[items[index].id] else { return }
            let id = items[index].id
            linkPools[id] = nil
            linkPoolNotices[id] = nil
            let recoverMissingCopy = items[index].recoverMissingCopyOnStart == true
            let provider = items[index].isCloudTask ? items[index].cloud : nil
            let configured = connectionLimit(for: provider)
            let fileSize = items[index].cloudShare?.fileSize ?? items[index].cloudDrive?.fileSize
            let requested = provider != nil && fileSize.map({ $0 < 4_194_304 }) == true ? 1 : configured
            let diskLimit = media.isHDD ? networkSettings.hddConnectionLimit : requested
            let reserved = provider.map { cloud in
                diskReservations.values.filter { $0.provider == cloud }.reduce(0) { $0 + $1.providerConnections }
            } ?? 0
            let providerConnections = provider == nil ? 0
                : min(requested, diskLimit, Self.cloudConnectionBudget - reserved)
            let limit = provider == nil ? (media.isHDD ? diskLimit : nil) : providerConnections
            diskReservations[id] = DiskReservation(media: media, connectionLimit: limit,
                                                   provider: provider, providerConnections: providerConnections)
            queuedDiskMedia[id] = nil
            items[index].linkPoolEnabled = networkSettings.linkPoolEnabled && networkSettings.linkPoolConfirmed
            items[index].status = .downloading
            guard saveOrReport() else {
                items[index].status = .paused
                items[index].error = "无法保存任务记录，已停止下载。"
                diskReservations[id] = nil
                return
            }
            if items[index].verificationPending == true {
                finishDownload(id)
            } else if recoverMissingCopy {
                startSharePreparation(id, recoverMissingCopy: true)
            } else if items[index].isCloudTask {
                startCloudPreparation(id)
            } else {
                start(id)
            }
        }
    }

    private func invalidateQueuedDiskMedia() {
        diskDetectionGeneration += 1
        pendingDiskDetections.removeAll()
        queuedDiskMedia.removeAll()
    }

    private func diskConnectionLimit(for item: DownloadItem, requested: Int) throws -> Int {
        guard let reservation = diskReservations[item.id] else {
            throw DownloadPerformanceError.diskReservationUnavailable
        }
        return min(requested, reservation.connectionLimit ?? requested)
    }

    @discardableResult
    private func scheduleConnectionRetry(_ id: UUID, message: String) -> Bool {
        guard !isPreparingToQuit, let index = index(for: id), items[index].status == .downloading else {
            return false
        }
        let count = retryCounts[id, default: 0]
        guard count < 2 else { return false }
        retryCounts[id] = count + 1
        items[index].status = .waitingRetry
        items[index].error = "连接失败：\(message)"
        items[index].retryNotice = "将在 3 分钟后自动重试（第 \(count + 1)/2 次）。"
        guard saveOrReport() else {
            retryCounts[id] = nil
            items[index].status = .failed
            items[index].error = "无法保存任务记录，已停止自动重试。"
            items[index].retryNotice = nil
            return true
        }
        enqueueRetry(id, after: retryDelay)
        return true
    }

    private func cooldownNotice(_ deadline: Date) -> String {
        let time = DateFormatter.localizedString(from: deadline, dateStyle: .short, timeStyle: .medium)
        return "请求受到限流，最早可在 \(time) 重试。"
    }

    private func recordRateLimit(_ id: UUID, error: RateLimitError) -> Date? {
        guard let index = index(for: id) else { return nil }
        let count = retryCounts[id, default: 0]
        let delay = rateLimitBaseDelay * (count == 0 ? 1 : 2)
        let fallback = Date().addingTimeInterval(delay)
        let deadline = max(fallback, error.retryAfter ?? fallback, items[index].retryNotBefore ?? fallback)
        items[index].retryNotBefore = deadline
        return deadline
    }

    @discardableResult
    private func scheduleRateLimitRetry(_ id: UUID, error: RateLimitError, safe: Bool = true) -> Bool {
        guard let index = index(for: id), items[index].status == .downloading,
              let deadline = recordRateLimit(id, error: error) else { return false }
        let count = retryCounts[id, default: 0]
        guard safe, !isPreparingToQuit, count < 2 else {
            items[index].retryNotice = cooldownNotice(deadline)
            return false
        }
        retryCounts[id] = count + 1
        items[index].status = .waitingRetry
        items[index].error = error.localizedDescription
        items[index].retryNotice = "\(cooldownNotice(deadline))（第 \(count + 1)/2 次自动重试）"
        guard saveOrReport() else {
            retryCounts[id] = nil
            items[index].status = .failed
            items[index].error = "无法保存任务记录，已停止自动重试。"
            items[index].retryNotice = cooldownNotice(deadline)
            return true
        }
        enqueueRetry(id, after: deadline.timeIntervalSinceNow)
        return true
    }

    private func enqueueRetry(_ id: UUID, after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in self?.runScheduledRetry(id) }
        retryTimers[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, min(delay, 86_400)), execute: work)
    }

    func retryNow(_ id: UUID) {
        guard !isPreparingToQuit, retryTimers[id] != nil else { return }
        if let index = index(for: id), let deadline = items[index].retryNotBefore, deadline > Date() { return }
        retryTimers.removeValue(forKey: id)?.cancel()
        runScheduledRetry(id)
    }

    private func runScheduledRetry(_ id: UUID) {
        retryTimers[id] = nil
        guard !isPreparingToQuit, let index = index(for: id), items[index].status == .waitingRetry else { return }
        if let deadline = items[index].retryNotBefore, deadline > Date() {
            enqueueRetry(id, after: deadline.timeIntervalSinceNow)
            return
        }
        items[index].status = .queued
        items[index].error = nil
        items[index].retryNotice = nil
        items[index].retryNotBefore = nil
        guard saveOrReport() else {
            items[index].status = .paused
            items[index].error = "无法保存任务记录，已停止自动重试。"
            return
        }
        drainDownloadQueue()
    }

    private func retryExhaustionSuffix(for id: UUID) -> String {
        retryCounts[id, default: 0] >= 2 ? "已自动重试 2 次。" : ""
    }

    func restoreShareCleanups() {
        var changed = false
        for item in items where item.status == .completed && item.cloudShare?.copiedFileID != nil {
            if let state = item.cloudShare,
               (state.sharedTemporaryFolder == true || [.aliyun, .pikpak, .tianyi, .pan115].contains(state.reference.cloud)),
               state.cleanupRequiresInspection == true || state.cleanupError != nil {
                if let index = index(for: item.id) {
                    if state.cleanupRequiresInspection != true || state.cleanupError == nil {
                        items[index].cloudShare?.cleanupRequiresInspection = true
                        items[index].cloudShare?.cleanupError =
                            "上次清理结果可能不确定，请先检查原账号回收站和临时目录，再决定是否重试。"
                        changed = true
                    }
                }
                continue
            }
            if downloadStorageSettings.autoClean && item.cloudShare?.cleanupAutomatically != false {
                retryShareCleanup(item.id)
            }
        }
        if changed { _ = saveOrReport() }
    }

    func retryShareCleanup(_ id: UUID) {
        startShareCleanup(id, removeCancelledRecord: false)
    }

    private func startShareCleanup(_ id: UUID, removeCancelledRecord: Bool) {
        guard shareCleanups[id] == nil, let index = index(for: id),
              items[index].status == (removeCancelledRecord ? .cancelled : .completed),
              items[index].cloudDrive == nil, let state = items[index].cloudShare,
              let copiedID = state.copiedFileID else { return }
        shareCleanups[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            var retryWaitingShared = false
            defer {
                self.shareCleanups[id] = nil
                if retryWaitingShared {
                    let waiting = self.items.filter { item in
                        guard item.status == .completed, let share = item.cloudShare else { return false }
                        return share.sharedTemporaryFolder == true && share.accountID == state.accountID
                            && share.reference.cloud == state.reference.cloud
                            && share.temporaryFolderID == state.temporaryFolderID
                            && share.cleanupError == Self.sharedCleanupWaiting
                    }
                    for item in waiting where self.downloadStorageSettings.autoClean
                        && item.cloudShare?.cleanupAutomatically != false {
                        self.retryShareCleanup(item.id)
                    }
                }
                self.finishTerminationIfReady()
            }
            do {
                if state.sharedTemporaryFolder == true {
                    let peers = self.items.filter { item in
                        guard item.id != id, let share = item.cloudShare else { return false }
                        return share.sharedTemporaryFolder == true && share.accountID == state.accountID
                            && share.reference.cloud == state.reference.cloud
                            && share.temporaryFolderID == state.temporaryFolderID
                    }
                    let blocked = peers.contains { item in
                        guard let share = item.cloudShare else { return false }
                        if share.copiedFileID == copiedID {
                            return removeCancelledRecord || item.status != .completed
                                || share.cleanupAutomatically == false
                        }
                        return [.transferRequested, .transferring].contains(share.phase)
                    }
                    if blocked {
                        guard let index = self.index(for: id) else { return }
                        self.items[index].cloudShare?.cleanupError = Self.sharedCleanupWaiting
                        _ = self.saveOrReport()
                        return
                    }
                    if peers.contains(where: {
                        $0.cloudShare?.copiedFileID == copiedID && self.shareCleanups[$0.id] != nil
                    }) {
                        guard let index = self.index(for: id) else { return }
                        self.items[index].cloudShare?.cleanupError = "其他任务正在清理共用副本；若未成功，可稍后重试。"
                        _ = self.saveOrReport()
                        return
                    }
                }
                guard copiedID != state.fileID, copiedID != state.temporaryFolderID, copiedID != "0" else {
                    throw CloudError.requestFailed("转存文件标识异常，未执行清理。")
                }
                guard let account = self.cloudAccountLookup?(state.accountID) else {
                    throw CloudError.requestFailed("原网盘账号不可用，请重新登录该账号。")
                }
                guard account.id == state.accountID, account.cloud == state.reference.cloud else {
                    throw CloudError.requestFailed("任务绑定的网盘账号类型不匹配，未执行清理。")
                }
                let client = try self.cloudServiceFactory(account)
                if state.sharedTemporaryFolder == true ||
                    [.aliyun, .pikpak, .tianyi, .pan115].contains(state.reference.cloud) || removeCancelledRecord {
                    guard let index = self.index(for: id) else { return }
                    self.items[index].cloudShare?.cleanupRequiresInspection = true
                    guard self.saveOrReport() else {
                        self.items[index].cloudShare?.cleanupError = "无法保存清理记录，未发送清理请求。"
                        return
                    }
                }
                let folder = try await client.cleanupTransfer(fileID: copiedID, sourceID: state.fileID,
                                                              directoryID: state.temporaryFolderID, taskID: id)
                guard let index = self.index(for: id), self.items[index].cloudShare?.copiedFileID == copiedID else { return }
                if removeCancelledRecord {
                    self.removeRecords { $0.id == id && $0.status == .cancelled }
                    if let remaining = self.index(for: id) {
                        self.items[remaining].cloudShare?.cleanupError = "副本删除请求已完成，但任务记录未能移除。请核实后选择「保留副本」仅移除记录。"
                    }
                    return
                }
                let aliases = self.items.filter { item in
                    guard state.sharedTemporaryFolder == true, item.id != id, item.status == .completed,
                          let share = item.cloudShare else { return false }
                    return share.sharedTemporaryFolder == true && share.accountID == state.accountID
                        && share.reference.cloud == state.reference.cloud
                        && share.temporaryFolderID == state.temporaryFolderID && share.copiedFileID == copiedID
                }
                for alias in aliases {
                    guard let aliasIndex = self.index(for: alias.id) else { continue }
                    self.items[aliasIndex].cloudShare?.copiedFileID = nil
                    self.items[aliasIndex].cloudShare?.cleanupError = nil
                    self.items[aliasIndex].cloudShare?.cleanupRequiresInspection = nil
                    self.items[aliasIndex].notice = "已请求删除共用的网盘副本；共享中转目录 \(state.folderName(taskID: id)) 会保留。"
                }
                self.items[index].cloudShare?.copiedFileID = nil
                self.items[index].cloudShare?.cleanupError = nil
                self.items[index].cloudShare?.cleanupRequiresInspection = nil
                switch folder {
                case .absent:
                    self.items[index].notice = "网盘副本和临时目录均已清理。"
                case .nonEmpty:
                    self.items[index].notice = "网盘副本已清理；Kiki-\(id.uuidString) 临时目录非空，已保留。"
                case .retained:
                    let name = state.folderName(taskID: id)
                    self.items[index].notice = state.sharedTemporaryFolder == true
                        ? "已请求删除网盘副本；共享中转目录 \(name) 会保留供后续任务使用。"
                        : "已请求删除网盘副本；\(name) 临时目录会保留，可自行检查并删除。"
                }
                if !self.saveOrReport() {
                    for alias in aliases {
                        if let aliasIndex = self.index(for: alias.id) { self.items[aliasIndex] = alias }
                    }
                    self.items[index].cloudShare?.copiedFileID = copiedID
                    if state.sharedTemporaryFolder == true ||
                        [.aliyun, .pikpak, .tianyi, .pan115].contains(state.reference.cloud) {
                        self.items[index].cloudShare?.cleanupRequiresInspection = true
                    }
                    self.items[index].cloudShare?.cleanupError = "副本删除请求已完成，但无法保存清理记录，请检查网盘后重试。"
                } else {
                    retryWaitingShared = state.sharedTemporaryFolder == true
                }
            } catch {
                guard let index = self.index(for: id) else { return }
                let inspection = self.items[index].cloudShare?.cleanupRequiresInspection == true
                    ? " 请先检查原账号回收站和临时目录，再决定是否重试。" : ""
                let prefix = removeCancelledRecord ? "任务记录已保留，" : "下载完成，但"
                self.items[index].cloudShare?.cleanupError =
                    "\(prefix)清理网盘副本失败：\(error.localizedDescription)\(inspection)"
                _ = self.saveOrReport()
            }
        }
    }

    func confirmShareCopyRemoved(_ id: UUID) {
        guard shareCleanups[id] == nil, let index = index(for: id),
              items[index].status == .completed, items[index].cloudShare?.copiedFileID != nil else { return }
        let previous = items[index]
        items[index].cloudShare?.copiedFileID = nil
        items[index].cloudShare?.cleanupError = nil
        items[index].cloudShare?.cleanupRequiresInspection = nil
        let name = previous.cloudShare?.folderName(taskID: id) ?? "Kiki-\(id.uuidString)"
        items[index].notice = previous.cloudShare?.sharedTemporaryFolder == true
            ? "已确认网盘副本清理；共享中转目录 \(name) 会保留。"
            : "已确认网盘副本清理；如 \(name) 临时目录仍存在，可自行检查并删除。"
        if !saveOrReport() { items[index] = previous }
    }

    func confirmShareTransferAbsent(_ id: UUID) {
        guard let index = index(for: id), items[index].cloudShare?.phase == .transferRequested,
              sharePreparations[id] == nil else { return }
        let previous = items[index]
        items[index].cloudShare?.phase = .transfer
        items[index].error = "请重新下载以再次尝试转存。"
        if !saveOrReport() { items[index] = previous }
    }

    private func startCloudPreparation(_ id: UUID) {
        guard let index = index(for: id) else { return }
        if items[index].cloudDrive != nil { startDrivePreparation(id) }
        else { startSharePreparation(id) }
    }

    private func recordDownloadHashes(_ hashes: [ContentHash], for id: UUID) throws {
        guard !hashes.isEmpty, let index = index(for: id) else { return }
        var saved = items[index].contentHashes ?? []
        for hash in hashes {
            if saved.contains(where: { $0.algorithm == hash.algorithm && $0.value != hash.value }) {
                if items[index].cloud == .quark { continue }
                throw CloudError.requestFailed("网盘返回的文件哈希与之前的记录不一致，已保留未完成文件。")
            }
            if !saved.contains(hash) { saved.append(hash) }
        }
        items[index].contentHashes = saved
        try persist()
    }

    private func startDrivePreparation(_ id: UUID, alternateLink: Bool = false, previousFailure: String? = nil,
                                       refreshURL: URL? = nil, forceRefresh: Bool = false) {
        guard sharePreparations[id] == nil else { return }
        sharePreparations[id] = Task { @MainActor [weak self] in
            await self?.prepareDrive(id, alternateLink: alternateLink, previousFailure: previousFailure,
                                     refreshURL: refreshURL, forceRefresh: forceRefresh)
        }
    }

    @MainActor
    private func prepareDrive(_ id: UUID, alternateLink: Bool, previousFailure: String?, refreshURL: URL?,
                              forceRefresh: Bool) async {
        defer {
            sharePreparations[id] = nil
            finishTerminationIfReady()
        }
        do {
            guard let index = index(for: id), let state = items[index].cloudDrive else { return }
            let item = items[index]
            let partial = item.validator == nil ? 0 : try progressSize(item)
            try checkDiskSpace(at: index, required: state.fileSize.map { max(0, $0 - min($0, partial)) })
            guard var account = cloudAccountLookup?(state.accountID) else {
                throw CloudError.requestFailed("创建任务的网盘账号不可用，请重新登录该账号。")
            }
            guard account.id == state.accountID, account.cloud == item.cloud else {
                throw CloudError.requestFailed("任务绑定的网盘账号类型不匹配。")
            }
            if !alternateLink, refreshURL == nil, !forceRefresh,
               try beginCachedXunleiResume(id, account: account) { return }
            var client = try cloudServiceFactory(account)
            if let refreshURL {
                account = try await refreshShareAccount(account, client: client, downloadURL: refreshURL)
                if stopSharePreparationIfNeeded(id) { return }
                client = try cloudServiceFactory(account)
            }
            let url = try await (alternateLink
                ? client.alternateStoredLink(fileID: state.fileID, directoryID: state.directoryID)
                : client.storedLink(fileID: state.fileID, directoryID: state.directoryID))
            let downloadCookie = try await client.downloadCookie(for: url)
            let hashes = await client.downloadHashes(for: url)
            if stopSharePreparationIfNeeded(id) { return }
            try recordDownloadHashes(hashes, for: id)
            if alternateLink, refreshURL == nil, let index = self.index(for: id), items[index].url == url {
                throw CloudError.requestFailed("备用入口返回相同链接，未重复下载。")
            }
            try await beginShareDownload(id, url: url, account: account, usedAlternateLink: alternateLink,
                                         downloadCookie: downloadCookie,
                                         poolSource: !alternateLink && refreshURL == nil && !forceRefresh
                                            ? .stored(fileID: state.fileID, directoryID: state.directoryID) : nil,
                                         poolClient: client)
        } catch {
            guard let index = index(for: id) else { return }
            if items[index].status == .pausing, let limited = error as? RateLimitError,
               let deadline = recordRateLimit(id, error: limited) {
                items[index].retryNotice = cooldownNotice(deadline)
            }
            if stopSharePreparationIfNeeded(id) { return }
            if let error = error as? InsufficientDiskSpace {
                pauseForDiskSpace(at: index, error: error)
            } else if let limited = error as? RateLimitError,
                      scheduleRateLimitRetry(id, error: limited) {
                return
            } else if !alternateLink, isRetryableConnectionError(error),
                      scheduleConnectionRetry(id, message: error.localizedDescription) {
                return
            } else {
                items[index].status = .failed
                items[index].error = (previousFailure ?? "") + "获取网盘文件下载链接失败："
                    + error.localizedDescription
                    + (isRetryableConnectionError(error) || error is RateLimitError ? retryExhaustionSuffix(for: id) : "")
                retryCounts[id] = nil
                _ = saveOrReport()
                if isPreparingToQuit { terminationError = items[index].error }
            }
        }
    }

    private func startSharePreparation(_ id: UUID, alternateLink: Bool = false, previousFailure: String? = nil,
                                       refreshURL: URL? = nil, forceRefresh: Bool = false, recoverMissingCopy: Bool = false) {
        guard sharePreparations[id] == nil else { return }
        sharePreparations[id] = Task { @MainActor [weak self] in
            await self?.prepareShare(id, alternateLink: alternateLink, previousFailure: previousFailure,
                                     refreshURL: refreshURL, forceRefresh: forceRefresh, recoverMissingCopy: recoverMissingCopy)
        }
    }

    @MainActor
    private func refreshShareAccount(_ account: CloudAccount, client: any CloudDownloadService,
                                     downloadURL: URL) async throws -> CloudAccount {
        let task: Task<CloudAccount, Error>
        let ownsTask: Bool
        if let existing = shareSessionRefreshes[account.id] {
            task = existing
            ownsTask = false
        } else {
            task = Task { try await client.refreshedAccount(for: downloadURL) }
            shareSessionRefreshes[account.id] = task
            ownsTask = true
        }
        defer { if ownsTask { shareSessionRefreshes[account.id] = nil } }
        let refreshed = try await task.value
        guard refreshed.id == account.id else { throw CloudError.invalidResponse }
        let jar = try CloudCookieJar(account: refreshed, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        guard jar.cookies(for: downloadURL).contains(where: { $0.name == "__puus" && !$0.value.isEmpty }) else {
            throw CloudError.requestFailed("新的会话 Cookie 不适用于下载地址，未扩大发送范围。")
        }
        return refreshed
    }

    @MainActor
    private func sharedFolder(taskID: UUID, account: CloudAccount, client: any CloudDownloadService) async throws -> String {
        let key = "\(account.cloud.rawValue):\(account.id)"
        while sharedFolderOwners[key] != nil {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try Task.checkCancellation()
        sharedFolderOwners[key] = taskID
        defer { sharedFolderOwners[key] = nil }
        return try await client.sharedTemporaryDirectory(name: "Kiki-Transit")
    }

    @MainActor
    private func prepareShare(_ id: UUID, alternateLink: Bool, previousFailure: String?, refreshURL: URL?,
                              forceRefresh: Bool, recoverMissingCopy: Bool) async {
        defer {
            sharePreparations[id] = nil
            finishTerminationIfReady()
        }
        var refreshing = refreshURL != nil
        do {
            guard let initialIndex = index(for: id), let state = items[initialIndex].cloudShare else { return }
            if state.phase == .direct || state.phase == .transfer || state.phase == .copied {
                let item = items[initialIndex]
                let partial = item.validator == nil ? 0 : try progressSize(item)
                try checkDiskSpace(at: initialIndex, required: state.fileSize.map { max(0, $0 - min($0, partial)) })
            }
            guard var account = cloudAccountLookup?(state.accountID) else {
                throw CloudError.requestFailed("创建任务的网盘账号不可用，请重新登录该账号。")
            }
            guard account.id == state.accountID, account.cloud == state.reference.cloud else {
                throw CloudError.requestFailed("任务绑定的网盘账号类型不匹配。")
            }
            if state.phase == .copied, state.copiedFileID != nil,
               !alternateLink, refreshURL == nil, !forceRefresh,
               try beginCachedXunleiResume(id, account: account) { return }
            var client = try cloudServiceFactory(account)
            if let refreshURL {
                let refreshed = try await refreshShareAccount(account, client: client, downloadURL: refreshURL)
                if stopSharePreparationIfNeeded(id) { return }
                account = refreshed
                client = try cloudServiceFactory(account)
                refreshing = false
            }
            if state.phase == .transferRequested {
                let warning = state.sharedTemporaryFolder == true ? "共享目录可能含其他任务的副本，请勿删除它们。" : ""
                throw CloudError.requestFailed("上次转存结果不确定。请检查原账号网盘中的 \(state.folderName(taskID: id)) 中转目录，确认本任务没有遗留副本后再重试。\(warning)")
            }
            var phase = state.phase
            if recoverMissingCopy, phase == .copied, let copyID = state.copiedFileID {
                do {
                    let url = try await client.storedLink(fileID: copyID)
                    let downloadCookie = try await client.downloadCookie(for: url)
                    let hashes = await client.downloadHashes(for: url)
                    if stopSharePreparationIfNeeded(id) { return }
                    try recordDownloadHashes(hashes, for: id)
                    try await beginShareDownload(id, url: url, account: account, downloadCookie: downloadCookie)
                    return
                } catch is XunleiDriveService.MissingItem {
                    if stopSharePreparationIfNeeded(id) { return }
                    guard let current = index(for: id), items[current].cloudShare?.copiedFileID == copyID,
                          let url = URL(string: state.reference.url) else { throw CloudError.invalidResponse }
                    items[current].url = url
                    items[current].cloudShare = CloudShareDownloadState(
                        accountID: state.accountID, reference: state.reference, directoryID: state.directoryID,
                        fileID: state.fileID, fileSize: state.fileSize, phase: .transfer
                    )
                    items[current].notice = "原迅雷副本已不存在，本次下载改用原分享重新转存。"
                    try persist()
                    phase = .transfer
                }
            }
            var source: CloudShareSource?
            if phase == .direct || phase == .transfer {
                source = try await client.source(share: state.reference, directory: state.directoryID,
                                                 fileID: state.fileID)
                guard source?.fileID == state.fileID, source?.shareID == state.reference.id else {
                    throw CloudError.requestFailed("无法确认分享文件来源，未开始下载。")
                }
                if let current = index(for: id), items[current].sharedStorage == true {
                    if let size = source?.fileSize, size != items[current].expected {
                        throw CloudError.requestFailed("分享文件大小已改变，未完成文件已保留。")
                    }
                }
                if stopSharePreparationIfNeeded(id) { return }
            }
            if phase == .direct, let source {
                var directURL: URL?
                do {
                    directURL = try await client.directLink(source: source)
                } catch {
                    if isRetryableConnectionError(error) || error is RateLimitError { throw error }
                    if stopSharePreparationIfNeeded(id) { return }
                    if let current = index(for: id), items[current].sharedStorage == true {
                        throw CloudError.requestFailed("无法重新获取原分享直链，未完成文件已保留：\(error.localizedDescription)")
                    }
                    let failure = error as NSError
                    NSLog("%@免转存取链失败（%@，%ld），尝试转存。", account.cloud.title, failure.domain, failure.code)
                    try updateSharePhase(id, .transfer)
                    phase = .transfer
                }
                if stopSharePreparationIfNeeded(id) { return }
                if let directURL {
                    let downloadCookie = try await client.downloadCookie(for: directURL)
                    let hashes = await client.downloadHashes(for: directURL)
                    if stopSharePreparationIfNeeded(id) { return }
                    try recordDownloadHashes(hashes, for: id)
                    try await beginShareDownload(id, url: directURL, account: account, downloadCookie: downloadCookie,
                                                 poolSource: !forceRefresh ? .direct(source) : nil,
                                                 poolClient: client)
                    return
                }
            }
            if phase == .transfer, let source {
                if stopSharePreparationIfNeeded(id) { return }
                guard let current = index(for: id) else { return }
                var folderID = items[current].cloudShare?.temporaryFolderID
                if folderID == nil {
                    let shared = account.cloud == .quark || account.cloud == .uc
                    folderID = try await (shared
                        ? sharedFolder(taskID: id, account: account, client: client)
                        : client.createTemporaryDirectory(name: "Kiki-\(id.uuidString)"))
                    guard let current = index(for: id) else { return }
                    items[current].cloudShare?.temporaryFolderID = folderID
                    items[current].cloudShare?.sharedTemporaryFolder = shared ? true : nil
                    try persist()
                    if stopSharePreparationIfNeeded(id) { return }
                }
                guard let folderID, !folderID.isEmpty, folderID != "0" else { throw CloudError.invalidResponse }
                guard let folderIndex = index(for: id) else { return }
                if items[folderIndex].cloudShare?.sharedTemporaryFolder == true {
                    while shareCleanups.contains(where: { entry in
                        guard let other = self.items.first(where: { $0.id == entry.key })?.cloudShare else {
                            return false
                        }
                        return other.sharedTemporaryFolder == true && other.accountID == account.id
                            && other.reference.cloud == account.cloud && other.temporaryFolderID == folderID
                    }) {
                        try await Task.sleep(nanoseconds: 100_000_000)
                        if stopSharePreparationIfNeeded(id) { return }
                    }
                }
                try updateSharePhase(id, .transferRequested)
                do {
                    guard let current = index(for: id), let currentState = items[current].cloudShare else {
                        throw CloudError.invalidResponse
                    }
                    let taskID = try await client.beginTransfer(source: source, directoryID: folderID,
                                                                directoryName: currentState.folderName(taskID: id))
                    guard let index = index(for: id) else { return }
                    items[index].cloudShare?.transferTaskID = taskID
                    try updateSharePhase(id, .transferring)
                    phase = .transferring
                } catch let error as CloudServiceError {
                    if case .rejected = error { try updateSharePhase(id, .transfer) }
                    throw error
                }
                if stopSharePreparationIfNeeded(id) { return }
            }
            if phase == .transferring {
                guard let index = index(for: id), let taskID = items[index].cloudShare?.transferTaskID else {
                    throw CloudError.invalidResponse
                }
                do {
                    let copiedID = try await client.transferResult(taskID: taskID)
                    guard let index = self.index(for: id), copiedID != state.fileID,
                          copiedID != items[index].cloudShare?.temporaryFolderID,
                          copiedID != "0", !copiedID.isEmpty else {
                        throw CloudError.requestFailed("转存文件标识异常，请检查网盘中的副本。")
                    }
                    items[index].cloudShare?.copiedFileID = copiedID
                    try updateSharePhase(id, .copied)
                    phase = .copied
                } catch let error as CloudServiceError {
                    if case .transferFailed = error {
                        if let index = self.index(for: id) { items[index].cloudShare?.transferTaskID = nil }
                        try updateSharePhase(id, .transfer)
                    }
                    throw error
                }
                if stopSharePreparationIfNeeded(id) { return }
            }
            if phase == .copied {
                guard let index = index(for: id), let copiedID = items[index].cloudShare?.copiedFileID else {
                    throw CloudError.invalidResponse
                }
                let directoryID = items[index].cloudShare?.temporaryFolderID
                let url = try await (alternateLink
                    ? client.alternateStoredLink(fileID: copiedID, directoryID: directoryID)
                    : client.storedLink(fileID: copiedID, directoryID: directoryID))
                let downloadCookie = try await client.downloadCookie(for: url)
                let hashes = await client.downloadHashes(for: url)
                if stopSharePreparationIfNeeded(id) { return }
                try recordDownloadHashes(hashes, for: id)
                if alternateLink, refreshURL == nil, let index = self.index(for: id), items[index].url == url {
                    throw CloudError.requestFailed("备用入口返回相同链接，未重复下载。")
                }
                try await beginShareDownload(id, url: url, account: account, usedAlternateLink: alternateLink,
                                             downloadCookie: downloadCookie,
                                             poolSource: !alternateLink && refreshURL == nil && !forceRefresh
                                                ? .stored(fileID: copiedID, directoryID: directoryID) : nil,
                                             poolClient: client)
            }
        } catch {
            guard let index = index(for: id) else { return }
            let uncertain = items[index].cloudShare?.phase == .transferRequested
            if items[index].status == .pausing, let limited = error as? RateLimitError,
               let deadline = recordRateLimit(id, error: limited) {
                items[index].retryNotice = cooldownNotice(deadline)
            }
            if stopSharePreparationIfNeeded(id) {
                if uncertain, let index = self.index(for: id) {
                    let name = items[index].cloudShare?.folderName(taskID: id) ?? "Kiki-\(id.uuidString)"
                    let warning = items[index].cloudShare?.sharedTemporaryFolder == true ? "共享目录可能含其他任务的副本，请勿删除它们。" : ""
                    items[index].error = "转存结果不确定，请检查原账号网盘中的 \(name) 中转目录后再重试。\(warning)"
                    _ = saveOrReport()
                }
                return
            }
            if let spaceError = error as? InsufficientDiskSpace {
                pauseForDiskSpace(at: index, error: spaceError)
                return
            }
            if let limited = error as? RateLimitError,
               scheduleRateLimitRetry(id, error: limited,
                                      safe: [.direct, .transferring, .copied].contains(items[index].cloudShare?.phase)) {
                return
            }
            if !alternateLink, refreshURL == nil, isRetryableConnectionError(error),
               [.direct, .transferring, .copied].contains(items[index].cloudShare?.phase),
               scheduleConnectionRetry(id, message: error.localizedDescription) {
                return
            }
            items[index].status = .failed
            let folderName = items[index].cloudShare?.folderName(taskID: id) ?? "Kiki-\(id.uuidString)"
            if uncertain {
                let warning = items[index].cloudShare?.sharedTemporaryFolder == true ? "共享目录可能含其他任务的副本，请勿删除它们。" : ""
                items[index].error = "转存结果不确定：\(error.localizedDescription)\n请检查原账号网盘中的 \(folderName) 中转目录，确认本任务没有遗留副本后再重试。\(warning)"
            } else if items[index].cloudShare?.phase == .transferring {
                items[index].error = "转存任务状态未确认：\(error.localizedDescription)。请保留 \(folderName) 中转目录并稍后重试。"
            } else if items[index].cloudShare?.phase == .copied {
                if error is XunleiDriveService.MissingItem {
                    items[index].error = recoverMissingCopy
                        ? "迅雷未找到新转存的副本，请稍后再试或检查原账号网盘。"
                        : "迅雷转存副本不存在。点击「重新下载」可从原分享重新转存并从头下载。"
                } else if let previousFailure {
                    let stage = refreshing ? "刷新会话 Cookie 失败" : "备用取链失败"
                    items[index].error = "\(previousFailure)\(stage)：\(error.localizedDescription)副本已保留，重试将使用现有副本。"
                } else {
                    items[index].error = "获取转存副本下载链接失败：\(error.localizedDescription)副本已保留，重试将使用现有副本。"
                }
            } else {
                items[index].error = "分享下载准备失败：\(error.localizedDescription)"
            }
            if isRetryableConnectionError(error) || error is RateLimitError {
                items[index].error = (items[index].error ?? "") + retryExhaustionSuffix(for: id)
            }
            retryCounts[id] = nil
            _ = saveOrReport()
            if isPreparingToQuit { terminationError = items[index].error }
        }
    }

    private func updateSharePhase(_ id: UUID, _ phase: CloudDownloadPhase) throws {
        guard let index = index(for: id), items[index].cloudShare != nil else { throw CloudError.invalidResponse }
        items[index].cloudShare?.phase = phase
        try persist()
    }

    private func fallbackToShareTransfer(_ id: UUID) throws {
        guard let index = index(for: id) else { throw CloudError.invalidResponse }
        try removePartial(items[index].partialURL)
        try removeSegments(items[index])
        try removePartial(items[index].checkpointURL)
        items[index].received = 0
        items[index].expected = 0
        items[index].validator = nil
        items[index].validatorURL = nil
        items[index].checkpointValidator = nil
        items[index].segments = nil
        items[index].sharedStorage = nil
        try updateSharePhase(id, .transfer)
    }

    private func startShareFallback(_ id: UUID) {
        do {
            try fallbackToShareTransfer(id)
            startSharePreparation(id)
        } catch {
            guard let index = index(for: id) else { return }
            items[index].status = .failed
            items[index].error = "无法准备转存：\(error.localizedDescription)"
            _ = saveOrReport()
        }
    }

    @MainActor
    private func beginShareDownload(_ id: UUID, url: URL, account: CloudAccount,
                                    usedAlternateLink: Bool = false,
                                    downloadCookie: CloudScopedDownloadCookie? = nil,
                                    poolSource: CloudLinkPoolSource? = nil,
                                    poolClient: (any CloudDownloadService)? = nil) async throws {
        guard let index = index(for: id) else { throw CloudError.invalidResponse }
        let downloadAccount: CloudAccount
        if account.cloud == .tianyi {
            guard let current = cloudAccountLookup?(account.id), current.cloud == .tianyi,
                  current.tianyiUserID == account.tianyiUserID,
                  current.tianyiSessionID == account.tianyiSessionID else {
                throw CloudError.requestFailed("天翼云盘原账号已变更，请重新登录并重试。")
            }
            downloadAccount = current
        } else {
            downloadAccount = account
        }
        let cookies = try CloudCookieJar(account: downloadAccount,
                                         storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        if let downloadCookie { try cookies.setDownloadCookie(downloadCookie, for: url) }
        let previous = items[index].url
        let changed = previous.scheme != url.scheme || previous.host != url.host
            || previous.port != url.port || previous.path != url.path
            || ([.xunlei, .pikpak, .tianyi, .pan115].contains(items[index].cloud)
                && items[index].validatorURL.map { $0 != url } == true)
        if items[index].sharedStorage == true, items[index].parallelDisabled != true {
            if previous != url {
                let original = items[index]
                guard let identity = CloudResumeIdentity(original), identity.accountID == account.id,
                      identity.provider == account.cloud, let originalValidator = original.validator,
                      let segments = original.segments else {
                    throw CloudError.requestFailed("无法确认网盘来源，未完成文件已保留。")
                }
                try validateSegments(segments, expected: original.expected)
                _ = try SharedParallelStorage.readRanges(item: original, segments: segments)
                let probe = CloudResumeProbe(url: url, cookies: cookies, expected: original.expected,
                                             configuration: shareSessionConfiguration())
                let response = try await probe.run()
                try Task.checkCancellation()
                guard let current = self.index(for: id), items[current].status == .downloading,
                      CloudResumeIdentity(items[current]) == identity, items[current].url == previous,
                      items[current].validator == originalValidator, items[current].segments == segments,
                      items[current].sharedStorage == true else {
                    throw CloudError.requestFailed("网盘任务状态已改变，未完成文件已保留。")
                }
                var updated = items[current]
                updated.url = url
                updated.checkpointValidator = original.checkpointValidator ?? originalValidator
                updated.validator = response.validator
                updated.validatorURL = response.url
                updated.providerConnectionLimit = response.connectionLimit == Int.max ? nil : response.connectionLimit
                updated.notice = "已按网盘来源标识和文件大小恢复分片；未逐字节验证旧数据。"
                if updated.linkPoolEnabled == true {
                    updated.notice! += "链接池未启用：恢复任务使用单链。"
                }
                items[current] = updated
                do {
                    try persist()
                } catch {
                    items[current] = original
                    throw error
                }
                start(id, skipProbe: true, cloudCookies: cookies, usedAlternateLink: usedAlternateLink)
                return
            }
        } else if changed {
            items[index].validator = nil
            items[index].validatorURL = nil
            items[index].checkpointValidator = nil
            items[index].providerConnectionLimit = nil
        }
        items[index].url = url
        let limit = try effectiveConnectionLimit(connectionLimit(for: items[index].cloud),
                                                 provider: items[index].cloud, urls: [url])
        let partial = try partialSize(items[index].partialURL)
        let shouldProbe = items[index].segments == nil && partial == 0 && limit > 1
        if shouldProbe { items[index].parallelDisabled = false }
        try persist()
        if items[index].linkPoolEnabled == true {
            let size = items[index].cloudDrive?.fileSize ?? items[index].cloudShare?.fileSize
            if let size, size >= 200 * 1024 * 1024, shouldProbe, let poolSource, let poolClient {
                linkPools[id] = try await prepareVerifiedLinkPool(
                    id, url: url, cookies: cookies, account: downloadAccount, expected: size,
                    source: poolSource, client: poolClient
                )
            } else {
                linkPoolNotices[id] = "链接池未启用：文件较小、大小未知或当前任务不支持安全预取。"
            }
        }
        try Task.checkCancellation()
        guard let current = self.index(for: id), items[current].status == .downloading,
              items[current].url == url else { throw CancellationError() }
        if !shouldProbe, let notice = linkPoolNotices.removeValue(forKey: id) {
            items[current].notice = notice
            try persist()
        }
        start(id, skipProbe: !shouldProbe, cloudCookies: cookies, usedAlternateLink: usedAlternateLink)
    }

    @MainActor
    private func prepareVerifiedLinkPool(_ id: UUID, url: URL, cookies: CloudCookieJar,
                                         account: CloudAccount, expected: Int64,
                                         source: CloudLinkPoolSource,
                                         client: any CloudDownloadService) async throws -> VerifiedCloudLinkPool? {
        let primary: CloudResumeResponse
        do {
            primary = try await CloudResumeProbe(url: url, cookies: cookies, expected: expected,
                                                  configuration: shareSessionConfiguration()).run()
        } catch {
            try Task.checkCancellation()
            if error is RateLimitError { throw error }
            let failure = error as NSError
            NSLog("链接池主链接验证失败（%@，%ld），使用单链。", failure.domain, failure.code)
            linkPoolNotices[id] = "链接池未启用：无法验证主链接，继续单链下载。"
            return nil
        }
        guard primary.validator.hasPrefix("\"") else {
            linkPoolNotices[id] = "链接池未启用：主链接未提供强 ETag，继续单链下载。"
            return nil
        }
        var links = [VerifiedCloudLink(url: url, cookies: cookies)]
        var seen = Set([url])
        var connectionLimit = primary.connectionLimit
        for _ in 0..<2 {
            try Task.checkCancellation()
            do {
                let (candidate, scopedCookie) = try await source.fetch(using: client)
                guard seen.insert(candidate).inserted else { continue }
                let candidateCookies = try CloudCookieJar(account: account,
                                                          storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
                if let scopedCookie { try candidateCookies.setDownloadCookie(scopedCookie, for: candidate) }
                let response = try await CloudResumeProbe(url: candidate, cookies: candidateCookies, expected: expected,
                                                          configuration: shareSessionConfiguration()).run()
                guard response.url == primary.url, response.validator == primary.validator,
                      candidateCookies.header(for: response.url) == cookies.header(for: primary.url) else {
                    continue
                }
                connectionLimit = min(connectionLimit, response.connectionLimit)
                links.append(VerifiedCloudLink(url: candidate, cookies: candidateCookies))
            } catch {
                try Task.checkCancellation()
                if error is RateLimitError { throw error }
                let failure = error as NSError
                NSLog("链接池备用链接验证失败（%@，%ld），停止预取。", failure.domain, failure.code)
                break
            }
        }
        guard links.count > 1 else {
            linkPoolNotices[id] = "链接池未启用：没有不同且可确认同一资源版本的直链，继续单链下载。"
            return nil
        }
        return VerifiedCloudLinkPool(links: links, response: CloudResumeResponse(
            url: primary.url, validator: primary.validator, connectionLimit: connectionLimit
        ))
    }

    private func beginCachedXunleiResume(_ id: UUID, account: CloudAccount) throws -> Bool {
        guard let index = index(for: id) else { return false }
        let item = items[index]
        guard item.cloud == .xunlei, item.validator != nil,
              let url = item.validatorURL, url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil,
              try progressSize(item) > 0 else { return false }
        let cookies = try CloudCookieJar(account: account,
                                         storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        start(id, skipProbe: true, cloudCookies: cookies, requestURL: url, usedCachedLink: true)
        return true
    }

    private func stopSharePreparationIfNeeded(_ id: UUID) -> Bool {
        guard let index = index(for: id) else {
            linkPools[id] = nil
            linkPoolNotices[id] = nil
            return true
        }
        if items[index].status != .downloading {
            linkPools[id] = nil
            linkPoolNotices[id] = nil
        }
        switch items[index].status {
        case .pausing:
            items[index].status = .paused
            _ = saveOrReport()
            return true
        case .cancelling:
            finishCancellation(id)
            return true
        case .downloading:
            return false
        default:
            return true
        }
    }

    private func start(_ id: UUID, skipProbe: Bool = false, cloudCookies: CloudCookieJar? = nil,
                       usedAlternateLink: Bool = false, requestURL: URL? = nil, usedCachedLink: Bool = false) {
        guard let index = index(for: id) else { return }
        do {
            if items[index].parallelDisabled == true, items[index].sharedStorage == true {
                try removePartial(items[index].partialURL)
                try removePartial(items[index].checkpointURL)
                items[index].sharedStorage = nil
                items[index].segments = nil
                try persist()
            }
            let item = items[index]
            if let segments = item.segments, item.parallelDisabled != true {
                try startParallel(item, segments: segments, cloudCookies: cloudCookies,
                                  requestURL: requestURL, usedCachedLink: usedCachedLink,
                                  usedAlternateLink: usedAlternateLink)
                return
            }
            let size = try partialSize(item.partialURL)
            let offset = item.validator == nil ? 0 : size
            let url = requestURL ?? item.url
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            if item.isCloudTask {
                guard let cloudCookies else {
                    throw CloudError.requestFailed("网盘下载会话不可用，请重试任务。")
                }
                request.httpShouldHandleCookies = false
                request.setValue(cloudCookies.header(for: url), forHTTPHeaderField: "Cookie")
                request.setValue(item.cloud.userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue(item.cloud.referer, forHTTPHeaderField: "Referer")
            }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let isProbe = !skipProbe && size == 0 && item.parallelDisabled != true
            if isProbe { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
            if offset > 0, let validator = item.validator {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
            let task = transferSession(cloud: item.isCloudTask).dataTask(with: request)
            task.taskDescription = id.uuidString
            transfers[id] = Transfer(task: task, partialURL: item.partialURL, offset: offset,
                                     hadPartial: size > 0, validator: item.validator, isProbe: isProbe,
                                     cloudCookies: cloudCookies, usedAlternateLink: usedAlternateLink,
                                     usedCachedLink: usedCachedLink)
            task.resume()
        } catch {
            linkPools[id] = nil
            linkPoolNotices[id] = nil
            if let spaceError = error as? InsufficientDiskSpace {
                pauseForDiskSpace(at: index, error: spaceError)
            } else {
                items[index].status = .failed
                items[index].error = "无法准备下载：\(error.localizedDescription)"
                _ = saveOrReport()
            }
        }
    }

    private func checkDiskSpace(at index: Int, required: Int64?) throws {
        guard let required else {
            items[index].spaceNotice = "文件大小未知，无法预先检查磁盘空间。"
            return
        }
        let available: Int64
        do {
            available = try availableDiskSpace(items[index].directory)
            guard available >= 0 else { throw DownloadFailure.unknownDiskSpace }
        } catch {
            items[index].spaceNotice = "无法读取目标磁盘可用空间，下载将继续；请检查磁盘空间。"
            return
        }
        items[index].spaceNotice = nil
        guard required <= available else { throw InsufficientDiskSpace(required: required, available: available) }
    }

    private func pauseForDiskSpace(at index: Int, error: InsufficientDiskSpace) {
        items[index].status = .paused
        items[index].error = error.localizedDescription
        _ = saveOrReport()
    }

    private func finishCancellation(_ id: UUID) {
        guard let index = index(for: id) else { return }
        clearUnfinishedDownload(at: index)
        _ = saveOrReport()
    }

    private func clearUnfinishedDownload(at index: Int) {
        retryCounts[items[index].id] = nil
        do {
            try removePartial(items[index].partialURL)
            try removeSegments(items[index])
            try removePartial(items[index].checkpointURL)
            items[index].status = .cancelled
            items[index].received = 0
            items[index].validator = nil
            items[index].checkpointValidator = nil
            items[index].error = nil
            items[index].segments = nil
            items[index].parallelDisabled = nil
            items[index].sharedStorage = nil
            items[index].recoverMissingCopyOnStart = nil
            items[index].verificationPending = nil
            items[index].notice = nil
            items[index].spaceNotice = nil
            items[index].retryNotice = nil
            items[index].retryNotBefore = nil
        } catch {
            items[index].status = .failed
            items[index].error = "无法清理未完成文件：\(error.localizedDescription)"
        }
    }

    private func partialSize(_ url: URL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else { throw DownloadFailure.invalidPartial }
        return size.int64Value
    }

    private func removePartial(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func removeSegments(_ item: DownloadItem) throws {
        for index in (item.segments ?? []).indices {
            try removePartial(item.segmentURL(index))
        }
    }

    private func progressSize(_ item: DownloadItem) throws -> Int64 {
        guard let segments = item.segments, item.parallelDisabled != true else {
            return try partialSize(item.partialURL)
        }
        try validateSegments(segments, expected: item.expected)
        if item.sharedStorage == true {
            return try SharedParallelStorage.readSizes(item: item, segments: segments).reduce(0, +)
        }
        return try segments.indices.reduce(Int64(0)) { total, index in
            let size = try partialSize(item.segmentURL(index))
            guard size <= segments[index].end - segments[index].start + 1 else {
                throw DownloadFailure.invalidPartial
            }
            return total + size
        }
    }

    private func restoreProgress(at index: Int) {
        do {
            items[index].received = try progressSize(items[index])
        } catch {
            items[index].status = .failed
            items[index].error = "无法恢复任务进度：\(error.localizedDescription)"
        }
    }

    func prioritizePlayback(_ id: UUID, offset: Int64, probeEnd: Int64? = nil) {
        guard let index = index(for: id), items[index].status == .downloading else { return }
        if let parallel = parallelTransfers[id] {
            if let probeEnd { parallel.transfer.prioritizeProbe(offset: offset, end: probeEnd) }
            else { parallel.transfer.prioritize(offset: offset) }
            return
        }
        guard items[index].isCloudTask, let transfer = transfers[id], !transfer.playbackProbeAttempted else { return }
        if let deadline = items[index].retryNotBefore, deadline > Date() {
            transfer.playbackProbeAttempted = true
            items[index].notice = "无法优先下载播放位置：\(cooldownNotice(deadline))"
            return
        }
        guard let cookies = transfer.cloudCookies,
              let validator = items[index].validator, transfer.expected >= 4_194_304,
              let response = transfer.task.response as? HTTPURLResponse,
              let responseURL = response.url, responseURL.scheme?.lowercased() == "https",
              response.value(forHTTPHeaderField: validator.hasPrefix("\"") ? "ETag" : "Last-Modified") == validator
        else {
            transfer.playbackProbeAttempted = true
            items[index].notice = "无法优先下载播放位置：文件较小或网盘未提供可验证的文件标识，继续顺序下载。"
            return
        }
        transfer.playbackProbeAttempted = true
        let token = UUID()
        let expected = transfer.expected
        let probe = CloudPlaybackProbe(url: responseURL, cookies: cookies, validator: validator, expected: expected,
                                       configuration: shareSessionConfiguration()) { [weak self, weak transfer] result in
            guard let self, self.cloudPlaybackProbes[id]?.token == token else { return }
            self.cloudPlaybackProbes[id] = nil
            guard let transfer, self.transfers[id] === transfer,
                  let index = self.index(for: id), self.items[index].status == .downloading else { return }
            switch result {
            case .success:
                guard transfer.task.response?.url == responseURL,
                      self.items[index].validator == validator,
                      transfer.expected == expected else { return }
                transfer.playbackPromotion = CloudPlaybackPromotion(offset: offset, probeEnd: probeEnd,
                                                                    responseURL: responseURL)
                transfer.task.cancel()
            case .failure(let error):
                self.items[index].notice = "无法优先下载播放位置：\(error.localizedDescription)"
                if let limited = error as? RateLimitError, let deadline = self.recordRateLimit(id, error: limited) {
                    self.items[index].retryNotice = self.cooldownNotice(deadline)
                    _ = self.saveOrReport()
                }
            }
        }
        cloudPlaybackProbes[id] = (token, probe)
        probe.start()
    }

    func cancelPlaybackPriority(_ id: UUID) {
        cloudPlaybackProbes.removeValue(forKey: id)?.probe.cancel()
        transfers[id]?.playbackProbeAttempted = false
        parallelTransfers[id]?.transfer.clearPlaybackPriority()
    }

    private func startParallel(_ item: DownloadItem, segments: [DownloadSegment],
                               cloudCookies: CloudCookieJar? = nil, requestURL: URL? = nil,
                               usedCachedLink: Bool = false, usedAlternateLink: Bool = false) throws {
        guard let validator = item.validator, !validator.isEmpty else {
            throw DownloadFailure.invalidPartial
        }
        try validateSegments(segments, expected: item.expected)
        guard let index = index(for: item.id) else { throw DownloadFailure.invalidPartial }
        let remaining = item.expected - (try progressSize(item))
        let (required, overflow) = remaining.addingReportingOverflow(item.sharedStorage == true ? 0 : item.expected)
        try checkDiskSpace(at: index, required: overflow ? Int64.max : required)
        let id = item.id
        let token = UUID()
        if item.isCloudTask, cloudCookies == nil { throw CloudError.requestFailed("网盘下载会话不可用，请重试任务。") }
        let urls = [item.url, item.validatorURL, requestURL].compactMap { $0 }
        let providerLimit = item.providerConnectionLimit ?? Int.max
        guard providerLimit > 0 else { throw DownloadPerformanceError.invalidProviderLimit }
        let provider = item.isCloudTask ? item.cloud : nil
        let requested = try diskConnectionLimit(for: item, requested: connectionLimit(for: provider))
        let candidatePool = linkPools.removeValue(forKey: id)
        let pool: VerifiedCloudLinkPool?
        if let candidatePool, !usedCachedLink, !usedAlternateLink,
           candidatePool.links.first?.url == (requestURL ?? item.url),
           candidatePool.response.url == item.validatorURL,
           candidatePool.response.validator == validator,
           candidatePool.response.connectionLimit > 1 {
            pool = candidatePool
            items[index].notice = "已启用链接池（\(candidatePool.links.count) 条已验证直链）。"
        } else {
            pool = nil
            if candidatePool != nil {
                items[index].notice = "链接池未启用：主链接的资源、版本或并发限制已改变，继续单链下载。"
            }
        }
        let poolLimit = pool?.response.connectionLimit ?? Int.max
        let limit = try effectiveConnectionLimit(min(requested, providerLimit, poolLimit),
                                                 provider: provider, urls: urls)
        let transfer = ParallelTransfer(item: item, segments: segments, validator: validator,
                                        configuration: item.isCloudTask ? shareSessionConfiguration() : downloadSessionConfiguration(),
                                        cloudCookies: cloudCookies, requestURL: requestURL, usedCachedLink: usedCachedLink,
                                        linkPool: pool,
                                        usedAlternateLink: usedAlternateLink, connectionLimit: limit,
                                        bufferBudget: writeBufferBudget,
                                        rateLimiter: rateLimiter,
                                        bufferMegabytes: downloadStorageSettings.bufferMegabytes,
                                        progress: { [weak self] received in
            guard let self, self.parallelTransfers[id]?.token == token,
                  let index = self.index(for: id) else { return }
            self.items[index].received = received
        }, notice: { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.parallelTransfers[id]?.token == token,
                      let index = self.index(for: id) else { return }
                self.items[index].notice = message
            }
        }, completed: { [weak self] result in
            self?.finishParallel(id, token: token, result: result)
        })
        parallelTransfers[id] = (token, transfer)
        transfer.start()
    }

    private func validateSegments(_ segments: [DownloadSegment], expected: Int64) throws {
        guard segments.count == 4, expected >= 4_194_304 else {
            throw DownloadFailure.invalidPartial
        }

        var next: Int64 = 0
        for segment in segments {
            guard segment.start == next, segment.end >= segment.start, segment.end < expected else {
                throw DownloadFailure.invalidPartial
            }
            next = segment.end + 1
        }
        guard next == expected else { throw DownloadFailure.invalidPartial }
    }

    private func makeSegments(expected: Int64) throws -> [DownloadSegment] {
        guard expected >= 4_194_304 else { throw DownloadFailure.invalidPartial }
        let size = expected / 4
        let remainder = expected % 4
        var start: Int64 = 0
        return (0..<4).map { index in
            let length = size + (Int64(index) < remainder ? 1 : 0)
            defer { start += length }
            return DownloadSegment(start: start, end: start + length - 1)
        }
    }

    private func promoteCloudPlayback(_ id: UUID, transfer: Transfer, promotion: CloudPlaybackPromotion) {
        guard let index = index(for: id) else { return }
        do {
            var item = items[index]
            guard item.isCloudTask, item.segments == nil, item.sharedStorage != true,
                  let cookies = transfer.cloudCookies, item.validator != nil,
                  transfer.expected == item.expected, item.received == transfer.received,
                  item.received <= item.expected else { throw DownloadFailure.invalidPartial }
            let segments = try makeSegments(expected: item.expected)
            try SharedParallelStorage.checkpointPrefix(item: item, segments: segments, length: item.received)
            item.segments = segments
            item.sharedStorage = true
            item.parallelDisabled = false
            item.validatorURL = promotion.responseURL
            item.notice = "已启用播放位置优先的网盘分片下载。"
            items[index] = item
            guard saveOrReport() else { throw DownloadFailure.storageUnavailable }
            try startParallel(item, segments: segments, cloudCookies: cookies,
                              requestURL: transfer.task.originalRequest?.url,
                              usedCachedLink: transfer.usedCachedLink, usedAlternateLink: transfer.usedAlternateLink)
            if let probeEnd = promotion.probeEnd {
                parallelTransfers[id]?.transfer.prioritizeProbe(offset: promotion.offset, end: probeEnd)
            } else {
                parallelTransfers[id]?.transfer.prioritize(offset: promotion.offset)
            }
        } catch {
            items[index].status = .failed
            items[index].error = "无法启用网盘播放优先下载，未完成文件已保留：\(error.localizedDescription)"
            _ = saveOrReport()
        }
    }

    private func finishParallel(_ id: UUID, token: UUID, result: ParallelResult) {
        guard let index = index(for: id), parallelTransfers[id]?.token == token else { return }
        if items[index].status == .cancelling {
            parallelTransfers[id] = nil
            finishCancellation(id)
        } else if items[index].status == .pausing {
            parallelTransfers[id] = nil
            if case .failed(let message) = result {
                items[index].status = .failed
                items[index].error = message
            } else {
                items[index].status = .paused
                if case .rateLimited(let error) = result, let deadline = recordRateLimit(id, error: error) {
                    items[index].retryNotice = cooldownNotice(deadline)
                }
            }
            _ = saveOrReport()
        } else {
            switch result {
            case .completed:
                if items[index].sharedStorage == true {
                    parallelTransfers[id] = nil
                    items[index].received = items[index].expected
                    if let size = items[index].cloudShare?.fileSize ?? items[index].cloudDrive?.fileSize,
                       size != items[index].expected {
                        items[index].status = .failed
                        items[index].error = "下载文件大小与网盘记录不一致，未保存文件。"
                        _ = saveOrReport()
                        finishTerminationIfReady()
                        return
                    }
                    finishDownload(id)
                    if isPreparingToQuit, items[index].status != .completed {
                        terminationError = items[index].error
                    }
                    finishTerminationIfReady()
                } else {
                    beginMerge(id, token: token)
                }
                return
            case .fallback(let message):
                parallelTransfers[id] = nil
                if items[index].isCloudTask {
                    items[index].status = .failed
                    items[index].error = "\(message)网盘未完成文件已保留，请重新下载。"
                    _ = saveOrReport()
                    break
                }
                items[index].parallelDisabled = true
                items[index].validator = nil
                items[index].checkpointValidator = nil
                items[index].received = 0
                items[index].expected = 0
                items[index].notice = "\(message)已切换单连接重新下载。"
                if saveOrReport() {
                    start(id, skipProbe: true)
                } else {
                    items[index].status = .failed
                    items[index].error = "无法保存任务记录，已停止下载。"
                }
            case .failed(let message):
                parallelTransfers[id] = nil
                items[index].status = .failed
                items[index].error = message
                _ = saveOrReport()
            case .connectionFailed(let message):
                parallelTransfers[id] = nil
                if !scheduleConnectionRetry(id, message: message) {
                    items[index].status = .failed
                    items[index].error = "连接失败：\(message)" + retryExhaustionSuffix(for: id)
                    _ = saveOrReport()
                }
            case .cloudCachedLinkExpired:
                parallelTransfers[id] = nil
                if items[index].cloudDrive != nil { startDrivePreparation(id, forceRefresh: true) }
                else { startSharePreparation(id, forceRefresh: true) }
            case .cloudLinkExpired:
                parallelTransfers[id] = nil
                if cloudLinkRefreshes[id, default: 0] < 1 {
                    cloudLinkRefreshes[id, default: 0] += 1
                    items[index].notice = "网盘下载链接已失效，正在重新获取并验证。"
                    if items[index].cloudDrive != nil { startDrivePreparation(id, forceRefresh: true) }
                    else { startSharePreparation(id, forceRefresh: true) }
                } else {
                    items[index].status = .failed
                    items[index].error = "网盘下载链接刷新后仍不可用，未完成文件已保留。"
                    _ = saveOrReport()
                }
            case .cloudRejected(let message, let refreshURL, let usedAlternate):
                parallelTransfers[id] = nil
                if items[index].cloudShare?.phase == .direct {
                    items[index].status = .failed
                    items[index].error = "\(message)网盘未完成文件已保留。"
                    _ = saveOrReport()
                } else if items[index].cloudShare?.phase == .copied, !usedAlternate {
                    startSharePreparation(id, alternateLink: true, previousFailure: message, refreshURL: refreshURL)
                } else if items[index].cloudDrive != nil, !usedAlternate {
                    startDrivePreparation(id, alternateLink: true, previousFailure: message, refreshURL: refreshURL)
                } else {
                    items[index].status = .failed
                    items[index].error = "\(message)网盘未完成文件已保留。"
                    _ = saveOrReport()
                }
            case .cloudRemoteFailure(let message):
                parallelTransfers[id] = nil
                items[index].status = .failed
                items[index].error = "\(message)网盘未完成文件已保留。"
                _ = saveOrReport()
            case .rateLimited(let error):
                parallelTransfers[id] = nil
                if !scheduleRateLimitRetry(id, error: error) {
                    items[index].status = .failed
                    items[index].error = error.localizedDescription + retryExhaustionSuffix(for: id)
                    _ = saveOrReport()
                }
            case .paused, .cancelled:
                parallelTransfers[id] = nil
                items[index].status = .failed
                items[index].error = "分片下载意外中止。"
                _ = saveOrReport()
            }
        }
        if isPreparingToQuit, items[index].status == .failed {
            terminationError = items[index].error ?? "无法暂停下载。"
        }
        if items[index].status == .failed { retryCounts[id] = nil }
        if items[index].status == .failed { cloudLinkRefreshes[id] = nil }
        finishTerminationIfReady()
    }

    private func beginMerge(_ id: UUID, token: UUID) {
        guard let index = index(for: id), parallelTransfers[id]?.token == token else { return }
        do {
            try checkDiskSpace(at: index, required: items[index].expected)
        } catch let error as InsufficientDiskSpace {
            parallelTransfers[id] = nil
            pauseForDiskSpace(at: index, error: error)
            finishTerminationIfReady()
            return
        } catch {
            parallelTransfers[id] = nil
            items[index].status = .failed
            items[index].error = error.localizedDescription
            _ = saveOrReport()
            finishTerminationIfReady()
            return
        }
        items[index].status = .finishing
        items[index].destination = nil
        guard saveOrReport() else {
            parallelTransfers[id] = nil
            items[index].status = .paused
            items[index].error = "无法保存任务记录，已停止合并。"
            if isPreparingToQuit { terminationError = items[index].error }
            finishTerminationIfReady()
            return
        }
        let item = items[index]
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try Self.mergeSegments(item) }
            DispatchQueue.main.async {
                guard let index = self.index(for: id), self.parallelTransfers[id]?.token == token else { return }
                self.parallelTransfers[id] = nil
                switch result {
                case .success:
                    self.items[index].received = item.expected
                    self.finishDownload(id)
                case .failure(let error):
                    self.items[index].status = .paused
                    self.items[index].error = "合并分片失败：\(error.localizedDescription)"
                    _ = self.saveOrReport()
                    if self.isPreparingToQuit { self.terminationError = self.items[index].error }
                }
                if self.isPreparingToQuit, self.items[index].status != .completed {
                    self.terminationError = self.items[index].error
                }
                self.finishTerminationIfReady()
            }
        }
    }

    private static func mergeSegments(_ item: DownloadItem) throws {
        guard let segments = item.segments else { throw DownloadFailure.invalidPartial }
        if FileManager.default.fileExists(atPath: item.partialURL.path) {
            try FileManager.default.removeItem(at: item.partialURL)
        }
        guard FileManager.default.createFile(atPath: item.partialURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw DownloadFailure.createPartial
        }
        let output = try FileHandle(forWritingTo: item.partialURL)
        var closed = false
        defer { if !closed { try? output.close() } }
        for (index, segment) in segments.enumerated() {
            let input = try FileHandle(forReadingFrom: item.segmentURL(index))
            var copied: Int64 = 0
            do {
                while let data = try input.read(upToCount: 1_048_576), !data.isEmpty {
                    copied += Int64(data.count)
                    guard copied <= segment.end - segment.start + 1 else {
                        throw DownloadFailure.invalidPartial
                    }
                    try output.write(contentsOf: data)
                }
                try input.close()
            } catch {
                try? input.close()
                throw error
            }
            guard copied == segment.end - segment.start + 1 else { throw DownloadFailure.invalidPartial }
        }
        try output.synchronize()
        try output.close()
        closed = true
    }

    private func index(for id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func transfer(for task: URLSessionTask) -> (UUID, Transfer)? {
        guard let description = task.taskDescription, let id = UUID(uuidString: description),
              let transfer = transfers[id], transfer.task === task else { return nil }
        return (id, transfer)
    }
}

extension DownloadManager: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard session.sessionDescription == "quark-share" else {
            completionHandler(request)
            return
        }
        var cookies: CloudCookieJar?
        var currentTransfer: Transfer?
        var cachedLink = false
        if Thread.isMainThread {
            if let transfer = transfer(for: task)?.1 {
                currentTransfer = transfer
                cookies = transfer.cloudCookies
                cachedLink = transfer.usedCachedLink
                if cachedLink { transfer.cachedLinkExpired = true }
            }
        } else {
            DispatchQueue.main.sync {
                if let transfer = self.transfer(for: task)?.1 {
                    currentTransfer = transfer
                    cookies = transfer.cloudCookies
                    cachedLink = transfer.usedCachedLink
                    if cachedLink { transfer.cachedLinkExpired = true }
                }
            }
        }
        if cachedLink { completionHandler(nil); return }
        if let transfer = currentTransfer, let cookies {
            do {
                transfer.providerConnectionLimit = try effectiveConnectionLimit(
                    transfer.providerConnectionLimit, provider: cookies.provider,
                    urls: [response.url, request.url].compactMap { $0 }
                )
            } catch {
                transfer.failure = error
                completionHandler(nil)
                return
            }
        }
        completionHandler(shareRedirectRequest(request, cookies: cookies))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        var current: (UUID, Transfer)?
        DispatchQueue.main.sync { current = self.transfer(for: dataTask) }
        guard let (id, transfer) = current else { completionHandler(.cancel); return }
        let request = dataTask.currentRequest
        Task { @MainActor in
            ResponseDiagnostics.shared.record(request: request, response: response, body: nil, download: true)
        }
        do {
            guard let response = response as? HTTPURLResponse else { throw DownloadFailure.invalidResponse }
            if transfer.usedCachedLink, [401, 403, 404, 410].contains(response.statusCode) {
                transfer.cachedLinkExpired = true
                transfer.failure = CloudError.requestFailed("原下载链接已失效。")
                completionHandler(.cancel)
                return
            }
            if response.statusCode == 429 {
                transfer.failure = RateLimitError.from(response)
                completionHandler(.cancel)
                return
            }
            if !(200...299).contains(response.statusCode) { transfer.remoteFailure = true }
            if response.statusCode == 412, transfer.cloudCookies != nil {
                transfer.status412 = true
                if let request = dataTask.currentRequest, let url = response.url,
                   requestCookieNames(request).contains("__pus"), !requestCookieNames(request).contains("__puus"),
                   transfer.cloudCookies?.cookies(for: url).contains(where: { $0.name == "__pus" }) == true {
                    transfer.sessionRefreshURL = url
                }
                transfer.failure = CloudError.requestFailed(
                    shareDownload412Message(responseURL: response.url, request: dataTask.currentRequest,
                                            provider: transfer.cloudCookies?.provider ?? .quark)
                )
                completionHandler(.cancel)
                return
            }
            if transfer.isProbe, response.statusCode == 206 || response.statusCode == 416 {
                var accepted = false
                try DispatchQueue.main.sync {
                    guard let index = self.index(for: id), self.transfers[id] === transfer,
                          self.items[index].status == .downloading else { return }
                    let range = response.value(forHTTPHeaderField: "Content-Range")
                        .flatMap(DownloadResponsePlan.parseContentRange)
                    let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                    let isCloud = self.items[index].isCloudTask
                    let finalURL = response.url
                    let validCloudURL = !isCloud || (finalURL?.scheme?.lowercased() == "https"
                        && finalURL?.host != nil && finalURL?.user == nil && finalURL?.password == nil)
                    let knownSize = self.items[index].cloudShare?.fileSize ?? self.items[index].cloudDrive?.fileSize
                    let providerLimit = try effectiveConnectionLimit(
                        transfer.providerConnectionLimit, provider: isCloud ? self.items[index].cloud : nil,
                        urls: [self.items[index].url, finalURL].compactMap { $0 }
                    )
                    let provider = isCloud ? self.items[index].cloud : nil
                    let limit = try self.diskConnectionLimit(for: self.items[index],
                                                            requested: min(self.connectionLimit(for: provider), providerLimit))
                    if isCloud {
                        self.items[index].providerConnectionLimit = providerLimit == Int.max ? nil : providerLimit
                    }
                    if response.statusCode == 206, let range, range.start == 0, range.end == 0,
                       range.total >= 4_194_304,
                       validCloudURL, (knownSize == nil || knownSize == range.total), limit > 1,
                       (response.expectedContentLength < 0 || response.expectedContentLength == 1),
                       (encoding == nil || encoding == "identity"),
                       let validator = DownloadResponsePlan.strongValidator(response) {
                        try self.checkDiskSpace(at: index, required: range.total)
                        let segments = try self.makeSegments(expected: range.total)
                        self.items[index].segments = segments
                        self.items[index].sharedStorage = true
                        self.items[index].validator = validator
                        if isCloud { self.items[index].validatorURL = finalURL }
                        self.items[index].expected = range.total
                        self.items[index].notice = "已启用分片下载（最多 \(limit) 路）。"
                        let name = DownloadUtilities.safeFilename(response.suggestedFilename)
                        if name != "download", !self.items[index].isCloudTask { self.items[index].name = name }
                        transfer.nextAction = .parallel
                    } else {
                        self.items[index].notice = "文件较小或服务器不支持可靠分片，使用单连接下载。"
                        transfer.nextAction = .single
                    }
                    if let notice = self.linkPoolNotices.removeValue(forKey: id) {
                        self.items[index].notice = (self.items[index].notice ?? "") + notice
                    }
                    guard self.saveOrReport() else { throw DownloadFailure.storageUnavailable }
                    accepted = true
                }
                if !accepted { transfer.nextAction = nil }
                completionHandler(.cancel)
                return
            }
            let plan: DownloadResponsePlan
            do {
                plan = try DownloadResponsePlan(response: response, offset: transfer.offset,
                                                validator: transfer.validator)
            } catch {
                transfer.remoteFailure = true
                throw error
            }
            var stopped = false
            try DispatchQueue.main.sync {
                guard let index = self.index(for: id), self.transfers[id] === transfer else {
                    stopped = true
                    return
                }
                guard self.items[index].status == .downloading else {
                    stopped = true
                    return
                }
                let knownTotal: Int64? = plan.total > 0 || response.expectedContentLength == 0 ? plan.total : nil
                let remaining = knownTotal.map { max(0, $0 - (plan.restart ? 0 : min($0, transfer.offset))) }
                try self.checkDiskSpace(at: index, required: remaining)
                if !FileManager.default.fileExists(atPath: transfer.partialURL.path) {
                    guard FileManager.default.createFile(atPath: transfer.partialURL.path, contents: nil,
                                                         attributes: [.posixPermissions: 0o600]) else {
                        throw DownloadFailure.createPartial
                    }
                }
                let file = try FileHandle(forWritingTo: transfer.partialURL)
                transfer.file = file
                if plan.restart {
                    try file.truncate(atOffset: 0)
                    transfer.received = 0
                    transfer.lastSync = 0
                }
                let position = try file.seekToEnd()
                guard plan.restart || position == UInt64(transfer.offset) else {
                    throw DownloadFailure.invalidPartial
                }
                transfer.expected = plan.total
                self.items[index].validator = plan.validator
                if [.xunlei, .pikpak, .tianyi, .pan115].contains(self.items[index].cloud), self.items[index].isCloudTask {
                    self.items[index].validatorURL = plan.validator == nil ? nil : response.url
                }
                self.items[index].received = transfer.received
                self.items[index].expected = plan.total
                let name = DownloadUtilities.safeFilename(response.suggestedFilename)
                if name != "download", !self.items[index].isCloudTask { self.items[index].name = name }
                self.items[index].error = plan.restart && transfer.hadPartial
                    ? "服务器未能安全续传，已从头下载。" : nil
                if transfer.isProbe {
                    self.items[index].notice = "服务器未提供分片响应，使用单连接下载。"
                    if let notice = self.linkPoolNotices.removeValue(forKey: id) {
                        self.items[index].notice! += notice
                    } else if self.linkPools[id] != nil {
                        self.items[index].notice! += "链接池未启用。"
                    }
                }
                guard self.saveOrReport() else { throw DownloadFailure.storageUnavailable }
            }
            if stopped { completionHandler(.cancel); return }
            transfer.alreadyComplete = plan.alreadyComplete
            completionHandler(plan.alreadyComplete ? .cancel : .allow)
        } catch {
            transfer.failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var current: (UUID, Transfer)?
        DispatchQueue.main.sync { current = self.transfer(for: dataTask) }
        guard let (id, transfer) = current, transfer.failure == nil else { return }
        do {
            guard let file = transfer.file else { throw DownloadFailure.invalidPartial }
            try file.write(contentsOf: data)
            transfer.received += Int64(data.count)
            if transfer.received - transfer.lastSync >= 1_048_576 {
                try file.synchronize()
                transfer.lastSync = transfer.received
            }
            if Date().timeIntervalSince(transfer.lastUpdate) >= 0.2 {
                transfer.lastUpdate = Date()
                let received = transfer.received
                DispatchQueue.main.async {
                    guard let index = self.index(for: id), self.transfers[id] === transfer else { return }
                    self.items[index].received = received
                }
            }
            guard !rateLimiter.consumeIfAvailable(data.count) else { return }
            dataTask.suspend()
            transfer.pendingRateCallbacks += 1
            rateLimiter.wait(for: dataTask, bytes: data.count) { [weak self, weak transfer] allowed in
                session.delegateQueue.addOperation {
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
            transfer.failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var current: (UUID, Transfer)?
        DispatchQueue.main.sync { current = self.transfer(for: task) }
        guard let (id, transfer) = current else { return }
        if transfer.pendingRateCallbacks > 0 {
            // URLSession may complete before the rate-limited callbacks are released.
            transfer.deferredCompletion = (session, task, error)
            if error != nil { rateLimiter.cancel(task) }
            return
        }
        do {
            try transfer.file?.synchronize()
            try transfer.file?.close()
        } catch {
            transfer.failure = transfer.failure ?? error
        }
        let received = transfer.received
        let failure = transfer.failure ?? (transfer.alreadyComplete || transfer.nextAction != nil ? nil : error)
        DispatchQueue.main.async {
            guard let index = self.index(for: id), self.transfers[id] === transfer else { return }
            self.cloudPlaybackProbes.removeValue(forKey: id)?.probe.cancel()
            self.transfers[id] = nil
            if transfer.nextAction != .parallel {
                self.linkPools[id] = nil
                self.linkPoolNotices[id] = nil
            }
            self.items[index].received = received
            if self.items[index].status == .cancelling {
                self.finishCancellation(id)
            } else if self.items[index].status == .pausing {
                if let limited = transfer.failure as? RateLimitError {
                    self.items[index].status = .paused
                    if let deadline = self.recordRateLimit(id, error: limited) {
                        self.items[index].retryNotice = self.cooldownNotice(deadline)
                    }
                } else if let failure = transfer.failure {
                    self.items[index].status = .failed
                    self.items[index].error = failure.localizedDescription
                } else {
                    self.items[index].status = .paused
                }
                _ = self.saveOrReport()
            } else if let promotion = transfer.playbackPromotion, transfer.failure == nil {
                self.promoteCloudPlayback(id, transfer: transfer, promotion: promotion)
            } else if let nextAction = transfer.nextAction, transfer.failure == nil {
                self.start(id, skipProbe: nextAction == .single, cloudCookies: transfer.cloudCookies,
                           usedAlternateLink: transfer.usedAlternateLink, requestURL: transfer.task.originalRequest?.url,
                           usedCachedLink: transfer.usedCachedLink)
            } else if let spaceError = failure as? InsufficientDiskSpace {
                self.pauseForDiskSpace(at: index, error: spaceError)
            } else if let limited = failure as? RateLimitError {
                if !self.scheduleRateLimitRetry(id, error: limited) {
                    self.items[index].status = .failed
                    self.items[index].error = limited.localizedDescription + self.retryExhaustionSuffix(for: id)
                        + (self.items[index].cloudShare?.phase == .copied ? "副本已保留，重试将使用现有副本。" : "")
                    _ = self.saveOrReport()
                }
            } else if let failure, isRetryableConnectionError(failure) {
                if !self.scheduleConnectionRetry(id, message: failure.localizedDescription) {
                    self.items[index].status = .failed
                    self.items[index].error = "连接失败：\(failure.localizedDescription)"
                        + self.retryExhaustionSuffix(for: id)
                        + (self.items[index].cloudShare?.phase == .copied ? "副本已保留，重试将使用现有副本。" : "")
                    _ = self.saveOrReport()
                }
            } else if transfer.cachedLinkExpired {
                if self.items[index].cloudDrive != nil {
                    self.startDrivePreparation(id, forceRefresh: true)
                } else {
                    self.startSharePreparation(id, forceRefresh: true)
                }
            } else if let failure,
                      self.items[index].cloudShare?.phase == .direct,
                      transfer.remoteFailure || failure is URLError {
                let failure = failure as NSError
                NSLog("%@免转存下载失败（%@，%ld），尝试转存。", self.items[index].cloud.title, failure.domain, failure.code)
                self.startShareFallback(id)
            } else if let failure, self.items[index].cloudShare?.phase == .copied,
                      transfer.status412, !transfer.usedAlternateLink {
                self.startSharePreparation(id, alternateLink: true, previousFailure: failure.localizedDescription,
                                           refreshURL: transfer.sessionRefreshURL)
            } else if let failure, self.items[index].cloudDrive != nil,
                      transfer.status412, !transfer.usedAlternateLink {
                self.startDrivePreparation(id, alternateLink: true, previousFailure: failure.localizedDescription,
                                           refreshURL: transfer.sessionRefreshURL)
            } else if let failure {
                self.items[index].status = .failed
                self.items[index].error = failure.localizedDescription
                    + (self.items[index].cloudShare?.phase == .copied ? "副本已保留，重试将使用现有副本。" : "")
                _ = self.saveOrReport()
            } else if transfer.expected > 0 && received != transfer.expected {
                if self.items[index].cloudShare?.phase == .direct {
                    self.startShareFallback(id)
                } else {
                    self.items[index].status = .failed
                    self.items[index].error = "文件长度不完整，未保存为完成的文件。"
                    _ = self.saveOrReport()
                }
            } else if let size = self.items[index].cloudShare?.fileSize ?? self.items[index].cloudDrive?.fileSize,
                      size != received {
                if self.items[index].cloudShare?.phase == .direct {
                    self.startShareFallback(id)
                } else {
                    self.items[index].status = .failed
                    self.items[index].error = self.items[index].cloudDrive == nil
                        ? "下载文件大小与分享记录不一致，未保存文件。"
                        : "下载文件大小与网盘记录不一致，未保存文件。"
                    _ = self.saveOrReport()
                }
            } else {
                self.finishDownload(id)
            }
            if self.isPreparingToQuit, self.items[index].status == .failed {
                self.terminationError = self.items[index].error ?? "无法暂停下载。"
            }
            if self.items[index].status == .failed { self.retryCounts[id] = nil }
            self.finishTerminationIfReady()
        }
    }

    private func finishDownload(_ id: UUID) {
        guard let index = index(for: id) else { return }
        guard downloadStorageSettings.strictVerify else {
            items[index].verificationPending = nil
            finishVerifiedDownload(id)
            return
        }
        let hashes = items[index].contentHashes ?? []
        guard !hashes.isEmpty else {
            finishWithoutHashVerification(id, reason: "没有可用的来源哈希")
            return
        }
        let file = items[index].partialURL
        let operation: () async throws -> IntegrityVerificationResult
        if items[index].isCloudTask && items[index].cloud == .quark {
            let accountID = items[index].cloudShare?.accountID ?? items[index].cloudDrive?.accountID
            guard let accountID, let validator = items[index].validator, let finalURL = items[index].validatorURL,
                  items[index].expected > 0 else {
                finishWithoutHashVerification(id, reason: "夸克来源哈希不可靠，缺少安全抽样所需的账号或来源标识")
                return
            }
            let accountLookup = cloudAccountLookup
            let url = items[index].url
            let expected = items[index].expected
            let configurations = (0..<4).map { _ in shareSessionConfiguration() }
            operation = {
                guard let account = await MainActor.run(body: { accountLookup?(accountID) }),
                      account.cloud == .quark else { return .sampleUnavailable }
                let cookies = try CloudCookieJar(account: account,
                                                 storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
                return try await sampleCloudIntegrity(file: file, url: url, finalURL: finalURL, cookies: cookies,
                                                      validator: validator, expected: expected,
                                                      configurations: configurations)
            }
        } else {
            operation = { try verifyContentHashes(hashes, file: file) ? .hashMatched : .mismatch }
        }
        items[index].status = .finishing
        items[index].destination = nil
        items[index].verificationPending = true
        guard saveOrReport() else {
            items[index].status = .paused
            items[index].error = "无法保存任务记录，已停止校验。"
            return
        }
        let verification = Task.detached(priority: .utility) {
            try await operation()
        }
        verifications[id] = verification
        Task { @MainActor in
            let result = await verification.result
            self.verifications[id] = nil
            guard let index = self.index(for: id) else {
                self.finishTerminationIfReady()
                return
            }
            if self.items[index].status == .pausing {
                self.items[index].status = .paused
                _ = self.saveOrReport()
            } else if self.items[index].status == .cancelling {
                self.finishCancellation(id)
            } else {
                switch result {
                case .success(.hashMatched):
                    self.items[index].verificationPending = nil
                    let notice = "严格校验通过：文件哈希与来源一致。"
                    self.items[index].notice = [self.items[index].notice, notice].compactMap { $0 }.joined(separator: " ")
                    self.finishVerifiedDownload(id)
                case .success(.sampleMatched(let matched, let total)):
                    self.finishWithoutHashVerification(id, reason: "夸克来源哈希不可靠，\(matched)/\(total) 段远端抽样一致")
                case .success(.sampleUnavailable):
                    self.finishWithoutHashVerification(id, reason: "夸克来源哈希不可靠，远端抽样不可用")
                case .success(.mismatch):
                    self.items[index].verificationPending = nil
                    self.items[index].status = .failed
                    self.items[index].error = "严格校验失败：文件哈希或抽样内容与来源不一致，未完成文件已保留。"
                    _ = self.saveOrReport()
                case .failure(let error):
                    self.items[index].status = .paused
                    self.items[index].error = "无法完成文件哈希校验，未完成文件已保留：\(error.localizedDescription)"
                    _ = self.saveOrReport()
                }
            }
            self.finishTerminationIfReady()
        }
    }

    private func finishWithoutHashVerification(_ id: UUID, reason: String) {
        guard let index = index(for: id) else { return }
        let notice = "严格校验降级：\(reason)，未完成哈希校验。"
        items[index].notice = [items[index].notice, notice].compactMap { $0 }.joined(separator: " ")
        items[index].verificationPending = nil
        finishVerifiedDownload(id)
    }

    private func finishVerifiedDownload(_ id: UUID) {
        guard let index = index(for: id) else { return }
        do {
            var suffix = 0
            while true {
                let filename = DownloadUtilities.numberedFilename(items[index].name, index: suffix)
                let destination = items[index].directory.appendingPathComponent(filename)
                items[index].status = .finishing
                items[index].destination = destination
                if items[index].cloudShare?.copiedFileID != nil {
                    items[index].cloudShare?.cleanupAutomatically = downloadStorageSettings.autoClean
                }
                try persist()
                do {
                    try FileManager.default.moveItem(at: items[index].partialURL, to: destination)
                    items[index].name = destination.lastPathComponent
                    items[index].status = .completed
                    items[index].recoverMissingCopyOnStart = nil
                    retryCounts[id] = nil
                    cloudLinkRefreshes[id] = nil
                    items[index].error = nil
                    do {
                        try removeSegments(items[index])
                        try removePartial(items[index].checkpointURL)
                        items[index].segments = nil
                        items[index].parallelDisabled = nil
                        items[index].sharedStorage = nil
                    } catch {
                        items[index].error = "下载完成，但无法清理分片：\(error.localizedDescription)"
                    }
                    if saveOrReport(), items[index].cloudShare?.copiedFileID != nil,
                       items[index].cloudShare?.cleanupAutomatically != false {
                        retryShareCleanup(id)
                    }
                    return
                } catch where (error as NSError).domain == NSCocoaErrorDomain
                    && (error as NSError).code == NSFileWriteFileExistsError {
                    suffix += 1
                }
            }
        } catch {
            items[index].status = items[index].segments != nil && items[index].parallelDisabled != true
                ? .paused : .failed
            items[index].error = "无法保存下载文件：\(error.localizedDescription)"
            _ = saveOrReport()
        }
    }
}

private struct InsufficientDiskSpace: LocalizedError {
    let required: Int64
    let available: Int64

    var errorDescription: String? {
        let needed = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
        let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
        return "目标磁盘空间不足：还需 \(needed)，可用 \(free)。请清理空间后继续。"
    }
}

private enum DownloadFailure: LocalizedError {
    case invalidResponse, invalidPartial, createPartial, storageUnavailable, unknownDiskSpace

    var errorDescription: String? {
        switch self {
        case .unknownDiskSpace: return "无法读取目标磁盘可用空间。"
        case .invalidResponse: return "服务器未返回有效的 HTTP 响应。"
        case .invalidPartial: return "无法读取未完成文件。"
        case .createPartial: return "无法创建未完成文件，请检查保存目录权限。"
        case .storageUnavailable: return "任务记录无法保存，已停止下载以保护进度。"
        }
    }
}
