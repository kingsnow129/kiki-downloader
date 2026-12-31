import Foundation

private struct SharedCheckpoint: Codable {
    let version: Int
    let validator: String
    let expected: Int64
    let segments: [DownloadSegment]
    let sizes: [Int64]
    let ranges: [StoredRange]?
}

struct StoredRange: Codable, Equatable {
    let start: Int64
    let end: Int64
}

private struct PendingWrite {
    let segment: Int
    let offset: Int64
    var data: Data
}

final class WriteBufferBudget {
    private let lock = NSLock()
    private var limit: Int
    private var plannedTasks: Int
    private var reserved = 0

    init(megabytes: Int) {
        limit = (megabytes == 0 ? 128 : megabytes) * 1024 * 1024
        plannedTasks = 3
    }

    init(bytes: Int, plannedTasks: Int = 1) {
        precondition(bytes > 0 && plannedTasks > 0)
        limit = bytes
        self.plannedTasks = plannedTasks
    }

    func setLimit(megabytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        limit = (megabytes == 0 ? 128 : megabytes) * 1024 * 1024
    }

    func setPlannedTasks(_ count: Int) {
        precondition(count > 0)
        lock.lock()
        defer { lock.unlock() }
        plannedTasks = count
    }

    func reserve(_ count: Int, owned: Int, taskMaximum: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        precondition(count >= 0 && owned >= 0 && owned <= reserved && taskMaximum > 0)
        let taskLimit = min(taskMaximum, max(1, limit / plannedTasks))
        guard count <= limit - min(reserved, limit),
              count <= taskLimit - min(owned, taskLimit) else { return false }
        reserved += count
        return true
    }

    func release(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        precondition(count >= 0 && count <= reserved)
        reserved -= count
    }
}

final class SharedParallelStorage {
    private let item: DownloadItem
    private let segments: [DownloadSegment]
    private let file: FileHandle
    private(set) var sizes: [Int64]
    private(set) var ranges: [StoredRange]
    private var pending: [PendingWrite] = []
    private var bufferedBytes = 0
    private let batchBytes: Int
    private let taskMaximum: Int
    private let budget: WriteBufferBudget?
    private var reservedBytes = 0

    deinit {
        budget?.release(reservedBytes)
    }

    init(item: DownloadItem, segments: [DownloadSegment], budget: WriteBufferBudget? = nil,
         bufferMegabytes: Int = 0) throws {
        self.item = item
        self.segments = segments
        self.ranges = try Self.readRanges(item: item, segments: segments)
        self.sizes = Self.counts(ranges: ranges, segments: segments)
        self.budget = budget
        let diskBatch = Self.batchLimit(for: item.directory)
        self.batchBytes = bufferMegabytes == 0 ? diskBatch : bufferMegabytes * 1024 * 1024
        self.taskMaximum = (diskBatch == 4 * 1024 * 1024 ? 32 : 64) * 1024 * 1024
        if !FileManager.default.fileExists(atPath: item.partialURL.path) {
            guard FileManager.default.createFile(atPath: item.partialURL.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw SharedStorageError.createFile
            }
        }
        self.file = try FileHandle(forWritingTo: item.partialURL)
        do {
            if !FileManager.default.fileExists(atPath: item.checkpointURL.path) {
                try saveCheckpoint(ranges)
            }
        } catch {
            try file.close()
            throw error
        }
    }

    static func readSizes(item: DownloadItem, segments: [DownloadSegment]) throws -> [Int64] {
        counts(ranges: try readRanges(item: item, segments: segments), segments: segments)
    }

    static func checkpointPrefix(item: DownloadItem, segments: [DownloadSegment], length: Int64) throws {
        guard let validator = item.validator, length >= 0, length <= item.expected,
              let size = try FileManager.default.attributesOfItem(atPath: item.partialURL.path)[.size] as? NSNumber,
              size.int64Value == length else {
            throw SharedStorageError.invalidCheckpoint
        }
        let ranges = length > 0 ? [StoredRange(start: 0, end: length)] : []
        let checkpoint = SharedCheckpoint(version: 2, validator: validator, expected: item.expected,
                                          segments: segments, sizes: counts(ranges: ranges, segments: segments),
                                          ranges: ranges)
        try JSONEncoder().encode(checkpoint).write(to: item.checkpointURL, options: .atomic)
    }

    static func readRanges(item: DownloadItem, segments: [DownloadSegment]) throws -> [StoredRange] {
        try readRanges(item: item, segments: segments, retryIfCreated: true)
    }

    private static func readRanges(
        item: DownloadItem, segments: [DownloadSegment], retryIfCreated: Bool
    ) throws -> [StoredRange] {
        let manager = FileManager.default
        let checkpointData = manager.fileExists(atPath: item.checkpointURL.path)
            ? try Data(contentsOf: item.checkpointURL) : nil
        let hasFile = manager.fileExists(atPath: item.partialURL.path)
        let fileSize: Int64
        if hasFile {
            let attributes = try manager.attributesOfItem(atPath: item.partialURL.path)
            guard let size = attributes[.size] as? NSNumber else { throw SharedStorageError.invalidCheckpoint }
            fileSize = size.int64Value
        } else {
            fileSize = 0
        }
        guard let checkpointData else {
            if fileSize > 0, retryIfCreated, manager.fileExists(atPath: item.checkpointURL.path) {
                return try readRanges(item: item, segments: segments, retryIfCreated: false)
            }
            guard fileSize == 0 else { throw SharedStorageError.invalidCheckpoint }
            return []
        }
        let checkpoint = try JSONDecoder().decode(SharedCheckpoint.self, from: checkpointData)
        guard (checkpoint.version == 1 || checkpoint.version == 2),
              checkpoint.validator == (item.checkpointValidator ?? item.validator),
              checkpoint.expected == item.expected, checkpoint.segments == segments,
              checkpoint.sizes.count == segments.count, fileSize <= item.expected else {
            throw SharedStorageError.invalidCheckpoint
        }
        if checkpoint.version == 2 {
            guard let ranges = checkpoint.ranges else { throw SharedStorageError.invalidCheckpoint }
            var previous: Int64 = 0
            for range in ranges {
                guard range.start >= previous, range.start >= 0, range.end > range.start,
                      range.end <= item.expected, hasFile, range.end <= fileSize else {
                    throw SharedStorageError.invalidCheckpoint
                }
                previous = range.end
            }
            guard counts(ranges: ranges, segments: segments) == checkpoint.sizes else {
                throw SharedStorageError.invalidCheckpoint
            }
            return ranges
        }
        var ranges: [StoredRange] = []
        for (index, segment) in segments.enumerated() {
            let size = checkpoint.sizes[index]
            guard size >= 0, size <= segment.end - segment.start + 1,
                  size == 0 || (hasFile && segment.start + size <= fileSize) else {
                throw SharedStorageError.invalidCheckpoint
            }
            if size > 0 { ranges.append(StoredRange(start: segment.start, end: segment.start + size)) }
        }
        return ranges
    }

    func append(_ data: Data, at index: Int) throws {
        guard index >= 0, index < segments.count else { throw SharedStorageError.invalidCheckpoint }
        let segment = segments[index]
        var offset = segment.start
        for range in ranges where range.start <= offset && range.end > offset { offset = range.end }
        try append(data, atOffset: offset, segment: index)
    }

    func append(_ data: Data, atOffset offset: Int64, segment index: Int) throws {
        guard index >= 0, index < segments.count, !data.isEmpty,
              offset >= segments[index].start, offset <= segments[index].end,
              Int64(data.count) <= segments[index].end - offset + 1 else {
            throw SharedStorageError.invalidCheckpoint
        }
        let end = offset + Int64(data.count)
        guard !ranges.contains(where: { $0.start < end && offset < $0.end }) else {
            throw SharedStorageError.invalidCheckpoint
        }
        var reserved = budget?.reserve(data.count, owned: reservedBytes, taskMaximum: taskMaximum) ?? false
        if budget != nil && !reserved {
            try flush()
            reserved = budget?.reserve(data.count, owned: reservedBytes, taskMaximum: taskMaximum) ?? false
        }
        if reserved { reservedBytes += data.count }
        if let position = pending.lastIndex(where: { $0.segment == index }),
           pending[position].offset + Int64(pending[position].data.count) == offset {
            pending[position].data.append(data)
        } else {
            pending.append(PendingWrite(segment: index, offset: offset, data: data))
        }
        ranges.append(StoredRange(start: offset, end: end))
        ranges.sort { $0.start < $1.start }
        var merged: [StoredRange] = []
        for range in ranges {
            if let last = merged.last, last.end == range.start {
                merged[merged.count - 1] = StoredRange(start: last.start, end: range.end)
            } else {
                merged.append(range)
            }
        }
        ranges = merged
        sizes = Self.counts(ranges: ranges, segments: segments)
        bufferedBytes += data.count
        if bufferedBytes >= batchBytes || (budget != nil && !reserved) { try flush() }
    }

    func flush() throws {
        guard bufferedBytes > 0 else { return }
        for write in pending {
            try file.seek(toOffset: UInt64(write.offset))
            try file.write(contentsOf: write.data)
        }
        try file.synchronize()
        try saveCheckpoint(ranges)
        pending.removeAll()
        bufferedBytes = 0
        budget?.release(reservedBytes)
        reservedBytes = 0
    }

    func close(flushPending: Bool) throws {
        defer {
            budget?.release(reservedBytes)
            reservedBytes = 0
        }
        do {
            if flushPending { try flush() }
        } catch {
            try file.close()
            throw error
        }
        try file.close()
    }

    private func saveCheckpoint(_ ranges: [StoredRange]) throws {
        guard let validator = item.checkpointValidator ?? item.validator else { throw SharedStorageError.invalidCheckpoint }
        let checkpoint = SharedCheckpoint(version: 2, validator: validator, expected: item.expected,
                                          segments: segments, sizes: Self.counts(ranges: ranges, segments: segments),
                                          ranges: ranges)
        try JSONEncoder().encode(checkpoint).write(to: item.checkpointURL, options: .atomic)
    }

    private static func counts(ranges: [StoredRange], segments: [DownloadSegment]) -> [Int64] {
        segments.map { segment in
            ranges.reduce(0) { total, range in
                total + max(0, min(range.end, segment.end + 1) - max(range.start, segment.start))
            }
        }
    }

    private static func batchLimit(for directory: URL) -> Int {
        if let raw = UserDefaults.standard.string(forKey: "kiki.diskMedia"),
           let mode = DiskMediaMode(rawValue: raw) {
            switch mode {
            case .ssd: return 4 * 1024 * 1024
            case .hdd: return 16 * 1024 * 1024
            case .auto: break
            }
        }
        do {
            let values = try directory.resourceValues(forKeys: [.volumeIsLocalKey])
            guard values.volumeIsLocal == true else {
                NSLog("Kiki: 无法确定本地磁盘类型，使用保守的批量写入设置。")
                return 16 * 1024 * 1024
            }
            var volume: AnyObject?
            try (directory as NSURL).getResourceValue(&volume, forKey: .volumeURLKey)
            guard let volumeURL = volume as? URL else {
                NSLog("Kiki: 无法确定磁盘挂载点，使用保守的批量写入设置。")
                return 16 * 1024 * 1024
            }
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            process.arguments = ["info", "-plist", volumeURL.path]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let properties = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let solidState = properties["SolidState"] as? Bool else {
                NSLog("Kiki: 无法识别磁盘类型，使用保守的批量写入设置。")
                return 16 * 1024 * 1024
            }
            return (solidState ? 4 : 16) * 1024 * 1024
        } catch {
            NSLog("Kiki: 无法识别磁盘类型，使用保守的批量写入设置：%@", error.localizedDescription)
            return 16 * 1024 * 1024
        }
    }
}

private enum SharedStorageError: LocalizedError {
    case invalidCheckpoint, createFile

    var errorDescription: String? {
        switch self {
        case .invalidCheckpoint: return "共写文件或进度记录无效，无法安全恢复下载。"
        case .createFile: return "无法创建未完成文件，请检查保存目录权限。"
        }
    }
}
