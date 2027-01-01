import CryptoKit
import Foundation

enum ContentHashAlgorithm: String, Codable, Hashable {
    case sha256, sha1, md5
}

actor DownloadHashStore {
    private var values: [URL: [ContentHash]] = [:]

    func set(_ hashes: [ContentHash], for url: URL) {
        values[url] = hashes
    }

    func get(_ url: URL) -> [ContentHash] {
        values[url] ?? []
    }
}

struct ContentHash: Codable, Equatable {
    let algorithm: ContentHashAlgorithm
    let value: String

    static func parse(_ raw: String?, algorithm: ContentHashAlgorithm) -> ContentHash? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let length: Int
        switch algorithm {
        case .sha256: length = 64
        case .sha1: length = 40
        case .md5: length = 32
        }
        guard value.utf8.count == length,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return ContentHash(algorithm: algorithm, value: value)
    }
}

func verifyContentHashes(_ hashes: [ContentHash], file: URL) throws -> Bool {
    guard !hashes.isEmpty else { throw CloudError.requestFailed("没有可用的文件哈希。") }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var sha256 = SHA256()
    var sha1 = Insecure.SHA1()
    var md5 = Insecure.MD5()
    let algorithms = Set(hashes.map(\.algorithm))
    while true {
        try Task.checkCancellation()
        let data = try handle.read(upToCount: 1_048_576) ?? Data()
        if data.isEmpty { break }
        if algorithms.contains(.sha256) { sha256.update(data: data) }
        if algorithms.contains(.sha1) { sha1.update(data: data) }
        if algorithms.contains(.md5) { md5.update(data: data) }
    }
    try Task.checkCancellation()
    var values: [ContentHashAlgorithm: String] = [:]
    if algorithms.contains(.sha256) { values[.sha256] = sha256.finalize().map { String(format: "%02x", $0) }.joined() }
    if algorithms.contains(.sha1) { values[.sha1] = sha1.finalize().map { String(format: "%02x", $0) }.joined() }
    if algorithms.contains(.md5) { values[.md5] = md5.finalize().map { String(format: "%02x", $0) }.joined() }
    return hashes.contains { values[$0.algorithm] == $0.value }
}
