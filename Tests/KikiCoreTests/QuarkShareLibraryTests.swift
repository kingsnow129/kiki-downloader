import Foundation
import Testing
@testable import KikiDownloader

@Suite
@MainActor
struct QuarkShareLibraryTests {
    @Test
    func differentProvidersKeepSeparateHistoryAndFavorites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = CloudShareLibrary(directory: directory)
        let quark = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        let uc = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        try library.record(quark, name: "Quark")
        try library.record(uc, name: "UC")
        try library.favorite(quark, name: "Quark", path: [.root], target: nil)
        try library.favorite(uc, name: "UC", path: [.root], target: nil)
        let restored = CloudShareLibrary(directory: directory)
        #expect(restored.history.count == 2)
        #expect(restored.favorites.count == 2)
        #expect(Set(restored.history.map { $0.reference.cloud.rawValue }) == ["quark", "uc"])
    }

    @Test
    func historyAndFavoritesPersistAndCanBeRemoved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = CloudShareLibrary(directory: directory)
        let reference = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "1234")
        let updated = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "5678")
        let path: [CloudShareDirectory] = [.root, CloudShareDirectory(id: "dir", name: "Folder")]
        let target = CloudFavoriteTarget(id: "file", name: "file.txt", isDirectory: false)
        try library.record(reference, name: "First")
        try library.record(updated, name: "Updated")
        try library.favorite(reference, name: "Link", path: [.root], target: nil)
        try library.favorite(reference, name: "file.txt", path: path, target: target)
        try library.favorite(updated, name: "file.txt", path: path, target: target)

        let restored = CloudShareLibrary(directory: directory)
        #expect(restored.history.count == 1)
        #expect(restored.history.first?.reference.passcode == "5678")
        #expect(restored.favorites.count == 2)
        #expect(restored.favorites.first?.path == path)
        #expect(restored.favorites.first?.reference.passcode == "5678")
        try restored.removeFavorite(try #require(restored.favorites.first?.id))
        try restored.removeHistory(try #require(restored.history.first?.id))
        let afterRemoval = CloudShareLibrary(directory: directory)
        #expect(afterRemoval.history.isEmpty)
        #expect(afterRemoval.favorites.count == 1)
        try afterRemoval.clearFavorites()
        #expect(CloudShareLibrary(directory: directory).favorites.isEmpty)
    }

    @Test
    func corruptLibraryIsReportedAndNotOverwritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("share-library.json")
        let original = Data("invalid".utf8)
        try original.write(to: url)
        let library = CloudShareLibrary(directory: directory)
        #expect(library.error != nil)
        let reference = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        #expect(throws: CloudError.self) { try library.record(reference, name: "Share") }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test
    func failedWriteDoesNotChangeLibrary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = CloudShareLibrary(directory: directory)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("share-library.json"),
                                                withIntermediateDirectories: false)
        let reference = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        #expect(throws: (any Error).self) { try library.record(reference, name: "Share") }
        #expect(library.history.isEmpty)
    }

    @Test
    func favoriteLocatesRenamedDirectoriesAndFilesByID() async throws {
        let reference = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        let record = CloudSavedShare(id: UUID(), reference: reference, name: "old.txt",
                                     path: [.root, CloudShareDirectory(id: "dir", name: "Old folder")],
                                     target: CloudFavoriteTarget(id: "file", name: "old.txt", isDirectory: false))
        let decoder = JSONDecoder()
        let folder = try decoder.decode(CloudFileEntry.self, from: Data(
            #"{"fid":"dir","file_name":"New folder","dir":true}"#.utf8
        ))
        let file = try decoder.decode(CloudFileEntry.self, from: Data(
            #"{"fid":"file","file_name":"new.txt","dir":false}"#.utf8
        ))
        let location = try await locateShareFavorite(record, rootEntries: [folder]) { id in
            #expect(id == "dir")
            return [file]
        }
        #expect(location.path.last?.name == "New folder")
        #expect(location.selectedID == "file")
        #expect(location.entries.first?.name == "new.txt")
    }

    @Test
    func favoriteReportsMissingOrAmbiguousTargets() async throws {
        let reference = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        let record = CloudSavedShare(id: UUID(), reference: reference, name: "file.txt", path: [.root],
                                     target: CloudFavoriteTarget(id: "old", name: "file.txt", isDirectory: false))
        let decoder = JSONDecoder()
        let first = try decoder.decode(CloudFileEntry.self, from: Data(
            #"{"fid":"one","file_name":"file.txt","dir":false}"#.utf8
        ))
        let second = try decoder.decode(CloudFileEntry.self, from: Data(
            #"{"fid":"two","file_name":"file.txt","dir":false}"#.utf8
        ))
        let fallback = try await locateShareFavorite(record, rootEntries: [first]) { _ in [] }
        #expect(fallback.selectedID == "one")
        do {
            _ = try await locateShareFavorite(record, rootEntries: [first, second]) { _ in [] }
            Issue.record("Expected an ambiguous favorite to fail")
        } catch {
            #expect(error.localizedDescription.contains("找不到"))
        }
    }
}
