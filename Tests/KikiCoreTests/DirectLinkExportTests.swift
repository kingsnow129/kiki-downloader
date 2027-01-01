import Foundation
import Testing
@testable import KikiDownloader

struct DirectLinkExportTests {
    private func item(name: String = "report.txt", path: [String] = [], cookie: String? = nil) throws -> DirectLinkItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "fid": "file", "file_name": name, "size": 7, "dir": false
        ])
        let entry = try JSONDecoder().decode(CloudFileEntry.self, from: data)
        return DirectLinkItem(file: CloudDownloadCandidate(entry: entry, directoryID: "parent", subdirectories: path),
                              url: URL(string: "https://example.test/download?token=abc")!, cookie: cookie)
    }

    @Test
    func formatsKeepPathsAndDoNotPutCookiesInPlainLinks() throws {
        let link = try item(name: "report's.txt", path: ["folder name"], cookie: "session=secret")
        let plain = formatDirectLinks([link], provider: .pan115, format: .plain)
        #expect(plain == "https://example.test/download?token=abc\n")
        #expect(!plain.contains("session=secret"))
        let curl = formatDirectLinks([link], provider: .pan115, format: .curl)
        #expect(curl.contains("--location"))
        #expect(!curl.contains("--max-redirs"))
        #expect(curl.contains("--cookie 'session=secret'"))
        #expect(curl.contains("'folder name/report'\\''s.txt'"))
        let aria = formatDirectLinks([link], provider: .pan115, format: .aria2)
        #expect(!aria.contains("--max-redirect"))
        #expect(aria.contains("'Cookie: session=secret'"))
        #expect(aria.contains("--dir 'folder name' --out 'report'\\''s.txt'"))
        let motrix = formatDirectLinks([link], provider: .pan115, format: .motrix)
        #expect(motrix.contains("Cookie（高级）：session=secret"))
        #expect(motrix.contains("文件名（高级）：report's.txt"))
        #expect(motrix.contains("相对目录：folder name"))
    }

    @Test
    func generatedCurlPreservesArgumentsWithoutExecutingFilename() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeCurl = root.appendingPathComponent("curl")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > arguments\n".utf8).write(to: fakeCurl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCurl.path)
        let link = try item(name: "report'$(touch INJECTED).txt", cookie: "session=secret")
        let command = formatDirectLinks([link], provider: .quark, format: .curl)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = root
        process.environment = ["PATH": root.path + ":/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("INJECTED").path))
        let arguments = try String(contentsOf: root.appendingPathComponent("arguments"), encoding: .utf8)
        #expect(arguments.contains("report'$(touch INJECTED).txt\n"))
        #expect(arguments.contains("--cookie\nsession=secret\n"))
    }

    @Test
    func curlWithCookieFollowsRedirects() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import sys
        from http.server import BaseHTTPRequestHandler, HTTPServer
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                with open(sys.argv[1], 'a') as log:
                    log.write(self.path + ' ' + str(self.headers.get('Cookie')) + '\\n')
                self.send_response(200 if self.path == '/other' else 302)
                if self.path != '/other': self.send_header('Location', '/other')
                self.end_headers()
                if self.path == '/other': self.wfile.write(b'downloaded')
            def log_message(self, format, *args): pass
        server = HTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """, root.appendingPathComponent("requests").path]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var line = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            line.append(byte)
        }
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))
        let original = try item(cookie: "session=secret")
        let link = DirectLinkItem(file: original.file, url: URL(string: "http://127.0.0.1:\(port)/start")!,
                                  cookie: original.cookie)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", formatDirectLinks([link], provider: .quark, format: .curl)]
        process.currentDirectoryURL = root
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(try String(contentsOf: root.appendingPathComponent("report.txt"), encoding: .utf8) == "downloaded")
        let requests = try String(contentsOf: root.appendingPathComponent("requests"), encoding: .utf8)
        #expect(requests == "/start session=secret\n/other session=secret\n")
    }

    @Test
    func exportedFileIsPrivateAndDoesNotFollowSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("links.txt")
        try Data("old".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try writeDirectLinkExport("new", to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "new")
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(permissions.intValue & 0o777 == 0o600)
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: (any Error).self) { try writeDirectLinkExport("bad", to: link) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "new")
    }
}
