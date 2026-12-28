import Foundation
import Testing
@testable import KikiCore

struct DownloadUtilitiesTests {
    @Test
    func testURLValidation() throws {
        #expect(try DownloadUtilities.parseURL("  https://example.com/a?q=1\n").host == "example.com")
        for invalid in ["", "ftp://example.com/file", "https:///file", "not a URL"] {
            #expect(throws: (any Error).self) {
                try DownloadUtilities.parseURL(invalid)
            }
        }
    }

    @Test
    func testSuggestedFilenameCannotEscapeDirectory() {
        #expect(DownloadUtilities.safeFilename("../../test.zip") == "test.zip")
        #expect(DownloadUtilities.safeFilename("..\\test.zip") == "test.zip")
        #expect(DownloadUtilities.safeFilename("..") == "download")
        #expect(DownloadUtilities.safeFilename(nil) == "download")
    }

    @Test
    func testMovingDoesNotOverwriteExistingFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("file.txt")
        let temporary = directory.appendingPathComponent("temporary")
        try Data("old".utf8).write(to: existing)
        try Data("new".utf8).write(to: temporary)

        let result = try DownloadUtilities.moveToAvailableFilename(
            from: temporary, to: directory, suggestedFilename: "file.txt"
        )
        #expect(result.lastPathComponent == "file (1).txt")
        #expect(try String(contentsOf: existing, encoding: .utf8) == "old")
        #expect(try String(contentsOf: result, encoding: .utf8) == "new")
    }
}
