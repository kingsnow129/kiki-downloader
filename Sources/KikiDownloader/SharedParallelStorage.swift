import Foundation

private struct SharedCheckpoint: Codable {
    let version: Int
    let validator: String
    let expected: Int64
    let segments: [DownloadSegment]
    let sizes: [Int64]
}

final class SharedParallelStorage {
    private let item: DownloadItem
    private let segments: [DownloadSegment]
    private let file: FileHandle
    private(set) var sizes: [Int64]
    private var buffers: [Data]
    private var bufferedBytes = 0
    private let batchBytes: Int

    init(item: DownloadItem, segments: [DownloadSegment]) throws {
        self.item = item
        self.segments = segments
        self.sizes = try Self.readSizes(item: item, segments: segments)
        self.buffers = segments.map { _ in Data() }
        self.batchBytes = Self.batchLimit(for: item.directory)
        if !FileManager.default.fileExists(atPath: item.partialURL.path) {
            guard FileManager.default.createFile(atPath: item.partialURL.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw SharedStorageError.createFile
            }
        }
        self.file = try FileHandle(forWritingTo: item.partialURL)
        do {
            if !FileManager.default.fileExists(atPath: item.checkpointURL.path) {
                try saveCheckpoint(sizes)
            }
        } catch {
            try file.close()
            throw error
        }
    }

    static func readSizes(item: DownloadItem, segments: [DownloadSegment]) throws -> [Int64] {
        let manager = FileManager.default
        let hasFile = manager.fileExists(atPath: item.partialURL.path)
        let fileSize: Int64
        if hasFile {
            let attributes = try manager.attributesOfItem(atPath: item.partialURL.path)
            guard let size = attributes[.size] as? NSNumber else { throw SharedStorageError.invalidCheckpoint }
            fileSize = size.int64Value
        } else {
            fileSize = 0
        }
        guard manager.fileExists(atPath: item.checkpointURL.path) else {
            guard fileSize == 0 else { throw SharedStorageError.invalidCheckpoint }
            return segments.map { _ in 0 }
        }
        let checkpoint = try JSONDecoder().decode(SharedCheckpoint.self, from: Data(contentsOf: item.checkpointURL))
        guard checkpoint.version == 1, checkpoint.validator == item.validator,
              checkpoint.expected == item.expected, checkpoint.segments == segments,
              checkpoint.sizes.count == segments.count, fileSize <= item.expected else {
            throw SharedStorageError.invalidCheckpoint
        }
        for (index, segment) in segments.enumerated() {
            let size = checkpoint.sizes[index]
            guard size >= 0, size <= segment.end - segment.start + 1,
                  size == 0 || (hasFile && segment.start + size <= fileSize) else {
                throw SharedStorageError.invalidCheckpoint
            }
        }
        return checkpoint.sizes
    }

    func append(_ data: Data, at index: Int) throws {
        guard index >= 0, index < segments.count,
              Int64(data.count) <= segments[index].end - segments[index].start + 1
                - sizes[index] - Int64(buffers[index].count) else {
            throw SharedStorageError.invalidCheckpoint
        }
        buffers[index].append(data)
        bufferedBytes += data.count
        if bufferedBytes >= batchBytes { try flush() }
    }

    func flush() throws {
        guard bufferedBytes > 0 else { return }
        var newSizes = sizes
        for index in segments.indices where !buffers[index].isEmpty {
            try file.seek(toOffset: UInt64(segments[index].start + sizes[index]))
            try file.write(contentsOf: buffers[index])
            newSizes[index] += Int64(buffers[index].count)
        }
        try file.synchronize()
        try saveCheckpoint(newSizes)
        sizes = newSizes
        buffers = segments.map { _ in Data() }
        bufferedBytes = 0
    }

    func close(flushPending: Bool) throws {
        do {
            if flushPending { try flush() }
        } catch {
            try file.close()
            throw error
        }
        try file.close()
    }

    private func saveCheckpoint(_ sizes: [Int64]) throws {
        guard let validator = item.validator else { throw SharedStorageError.invalidCheckpoint }
        let checkpoint = SharedCheckpoint(version: 1, validator: validator, expected: item.expected,
                                          segments: segments, sizes: sizes)
        try JSONEncoder().encode(checkpoint).write(to: item.checkpointURL, options: .atomic)
    }

    private static func batchLimit(for directory: URL) -> Int {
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
