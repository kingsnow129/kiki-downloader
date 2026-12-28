import Combine
import Foundation

struct CloudShareDirectory: Codable, Identifiable, Equatable {
    let id: String
    let name: String

    static let root = CloudShareDirectory(id: "0", name: "分享根目录")
}

struct CloudFavoriteTarget: Codable {
    let id: String
    let name: String
    let isDirectory: Bool
}

struct CloudSavedShare: Codable, Identifiable {
    let id: UUID
    let reference: CloudShareReference
    let name: String
    let path: [CloudShareDirectory]
    let target: CloudFavoriteTarget?
}

private struct CloudShareLibraryState: Codable {
    var history: [CloudSavedShare] = []
    var favorites: [CloudSavedShare] = []
}

@MainActor
final class CloudShareLibrary: ObservableObject {
    @Published private(set) var history: [CloudSavedShare] = []
    @Published private(set) var favorites: [CloudSavedShare] = []
    @Published private(set) var error: String?
    private let file: URL
    private var available = true

    init(directory: URL? = nil) {
        let directory = directory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("KikiDownloader", isDirectory: true)
        file = directory.appendingPathComponent("share-library.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if FileManager.default.fileExists(atPath: file.path) {
                let state = try JSONDecoder().decode(CloudShareLibraryState.self, from: Data(contentsOf: file))
                history = state.history
                favorites = state.favorites
            }
        } catch {
            available = false
            self.error = "无法加载分享收藏和历史：\(error.localizedDescription)。请检查数据后重新启动。"
        }
    }

    func record(_ reference: CloudShareReference, name: String) throws {
        var updated = history.filter { $0.reference.id != reference.id || $0.reference.cloud != reference.cloud }
        updated.insert(CloudSavedShare(id: UUID(), reference: reference, name: name,
                                       path: [.root], target: nil), at: 0)
        try save(history: updated, favorites: favorites)
    }

    func favorite(_ reference: CloudShareReference, name: String, path: [CloudShareDirectory],
                  target: CloudFavoriteTarget?) throws {
        let same: (CloudSavedShare) -> Bool = {
            $0.reference.id == reference.id && $0.reference.cloud == reference.cloud && $0.target?.id == target?.id
        }
        let existingID = favorites.first(where: same)?.id ?? UUID()
        var updated = favorites.filter { !same($0) }
        updated.insert(CloudSavedShare(id: existingID, reference: reference, name: name,
                                       path: path, target: target), at: 0)
        try save(history: history, favorites: updated)
    }

    func removeHistory(_ id: UUID) throws {
        try save(history: history.filter { $0.id != id }, favorites: favorites)
    }

    func removeFavorite(_ id: UUID) throws {
        try save(history: history, favorites: favorites.filter { $0.id != id })
    }

    func clearHistory() throws { try save(history: [], favorites: favorites) }
    func clearFavorites() throws { try save(history: history, favorites: []) }

    private func save(history: [CloudSavedShare], favorites: [CloudSavedShare]) throws {
        guard available else {
            throw CloudError.requestFailed("分享收藏和历史存储不可用，请检查数据后重新启动。")
        }
        let data = try JSONEncoder().encode(CloudShareLibraryState(history: history, favorites: favorites))
        try data.write(to: file, options: .atomic)
        self.history = history
        self.favorites = favorites
    }
}

struct CloudFavoriteLocation {
    let path: [CloudShareDirectory]
    let entries: [CloudFileEntry]
    let selectedID: String
}

func locateShareFavorite(
    _ saved: CloudSavedShare, rootEntries: [CloudFileEntry],
    list: (String) async throws -> [CloudFileEntry]
) async throws -> CloudFavoriteLocation {
    guard let target = saved.target, saved.path.first?.id == CloudShareDirectory.root.id else {
        throw CloudError.requestFailed("收藏记录无效，无法定位文件。")
    }
    var path: [CloudShareDirectory] = [.root]
    var entries = rootEntries
    for component in saved.path.dropFirst() {
        try Task.checkCancellation()
        guard let directory = matchShareEntry(entries, id: component.id, name: component.name,
                                               isDirectory: true) else {
            throw CloudError.requestFailed("收藏的文件所在目录找不到了，分享可能已更改。")
        }
        entries = try await list(directory.id)
        path.append(CloudShareDirectory(id: directory.id, name: directory.name))
    }
    try Task.checkCancellation()
    guard let entry = matchShareEntry(entries, id: target.id, name: target.name,
                                      isDirectory: target.isDirectory) else {
        throw CloudError.requestFailed("收藏的文件找不到了，分享可能已更改。")
    }
    return CloudFavoriteLocation(path: path, entries: entries, selectedID: entry.id)
}

private func matchShareEntry(_ entries: [CloudFileEntry], id: String, name: String,
                             isDirectory: Bool) -> CloudFileEntry? {
    if let match = entries.first(where: { $0.id == id && $0.isDirectory == isDirectory }) {
        return match
    }
    let matches = entries.filter { $0.name == name && $0.isDirectory == isDirectory }
    return matches.count == 1 ? matches.first : nil
}
