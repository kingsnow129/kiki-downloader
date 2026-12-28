import Foundation
import Testing
@testable import KikiDownloader

struct ResumeTests {
    @Test
    func taskCategoriesKeepPausedAndRetryingDownloadsTogether() {
        let statuses: [DownloadStatus] = [.downloading, .waitingRetry, .paused, .pausing,
                                          .cancelling, .finishing, .cancelled, .failed, .completed]
        #expect(statuses.filter(DownloadTaskFilter.active.matches) ==
                [.downloading, .waitingRetry, .paused, .pausing, .cancelling, .finishing])
        #expect(statuses.filter(DownloadTaskFilter.failed.matches) == [.cancelled, .failed])
        #expect(statuses.filter(DownloadTaskFilter.completed.matches) == [.completed])
        #expect(statuses.filter(DownloadTaskFilter.all.matches) == statuses)
    }

    @Test
    func speedUsesElapsedTimeAndDiscardsPausedOrRestartedSamples() {
        var samples = DownloadSpeedSamples()
        var item = DownloadItem(id: UUID(), url: URL(string: "https://example.test/file")!,
                                directory: FileManager.default.temporaryDirectory, name: "file")
        item.received = 500
        samples.sample([item], at: 1)
        item.received = 2500
        samples.sample([item], at: 3.5)
        #expect(samples.rates[item.id] == 800)
        item.received = 0
        samples.sample([item], at: 4.5)
        #expect(samples.rates[item.id] == nil)
        item.status = .paused
        samples.sample([item], at: 5.5)
        item.status = .downloading
        item.received = 1000
        samples.sample([item], at: 6.5)
        #expect(samples.rates[item.id] == nil)
    }

    @Test
    func retryAfterAcceptsSecondsAndHTTPDateWithoutShorteningLongDelays() throws {
        let url = try #require(URL(string: "https://example.test/file"))
        let now = Date(timeIntervalSince1970: 1_445_412_000)
        func response(_ value: String) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                         headerFields: ["Retry-After": value]))
        }
        #expect(RateLimitError.retryAfter(from: try response("120"), now: now) == now.addingTimeInterval(120))
        #expect(RateLimitError.retryAfter(from: try response("Wed, 21 Oct 2015 07:28:00 GMT"), now: now)
                == Date(timeIntervalSince1970: 1_445_412_480))
        #expect(RateLimitError.retryAfter(from: try response("invalid"), now: now) == nil)
        #expect(RateLimitError.retryAfter(from: try response("9999999999999999999999999"), now: now)
                == .distantFuture)
    }

    @Test
    func validatesPartialResponses() throws {
        let url = URL(string: "https://example.com/file")!
        func response(_ code: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        }

        let valid = try DownloadResponsePlan(
            response: response(206, ["Content-Range": "bytes 5-9/10", "Content-Length": "5", "ETag": "\"v1\""]),
            offset: 5, validator: "\"v1\""
        )
        #expect(!valid.restart && valid.total == 10)
        #expect(throws: (any Error).self) {
            try DownloadResponsePlan(
                response: response(206, ["Content-Range": "bytes 4-9/10", "ETag": "\"v1\""]),
                offset: 5, validator: "\"v1\""
            )
        }
        #expect(throws: (any Error).self) {
            try DownloadResponsePlan(
                response: response(206, ["Content-Range": "bytes 5-9/10", "ETag": "\"v2\""]),
                offset: 5, validator: "\"v1\""
            )
        }
        let fallback = try DownloadResponsePlan(
            response: response(200, ["Content-Length": "10", "ETag": "\"v2\""]),
            offset: 5, validator: "\"v1\""
        )
        #expect(fallback.restart && fallback.validator == "\"v2\"")
        let complete = try DownloadResponsePlan(
            response: response(416, ["Content-Range": "bytes */10", "ETag": "\"v1\""]),
            offset: 10, validator: "\"v1\""
        )
        #expect(complete.alreadyComplete && complete.total == 10)
        let modified = "Wed, 21 Oct 2015 07:28:00 GMT"
        let older = try DownloadResponsePlan(
            response: response(200, ["Last-Modified": modified, "Date": "Wed, 21 Oct 2015 07:30:00 GMT"]),
            offset: 0, validator: nil
        )
        #expect(older.validator == modified)
        let recent = try DownloadResponsePlan(
            response: response(200, ["Last-Modified": modified, "Date": "Wed, 21 Oct 2015 07:28:30 GMT"]),
            offset: 0, validator: nil
        )
        #expect(recent.validator == nil)
    }

    @Test @MainActor
    func corruptTaskRecordsAreNotOverwritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("tasks.json")
        let invalid = Data("invalid task data".utf8)
        try invalid.write(to: state)
        let manager = DownloadManager(stateDirectory: directory)
        #expect(manager.storageError != nil)
        #expect(!manager.add("https://example.com/file"))
        #expect(try Data(contentsOf: state) == invalid)
    }

    @Test @MainActor
    func terminationIsBlockedWhenStateCannotBeSaved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("state")
        let manager = DownloadManager(stateDirectory: state)
        try FileManager.default.removeItem(at: state)
        var completed = false
        var result: String?
        manager.pauseForTermination {
            completed = true
            result = $0
        }
        #expect(completed)
        #expect(result != nil)
        #expect(!manager.isPreparingToQuit)
        #expect(manager.storageError != nil)
    }

    @Test @MainActor
    func invalidSegmentStateDoesNotBlockOtherTasks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://example.com/file")!
        var damaged = DownloadItem(id: UUID(), url: url, directory: directory, name: "damaged")
        damaged.expected = 4_194_304
        damaged.validator = "\"v1\""
        damaged.segments = [DownloadSegment(start: 0, end: Int64.max)]
        let healthy = DownloadItem(id: UUID(), url: url, directory: directory, name: "healthy")
        try JSONEncoder().encode([damaged, healthy]).write(to: directory.appendingPathComponent("tasks.json"))
        let manager = DownloadManager(stateDirectory: directory)
        #expect(manager.storageError == nil)
        #expect(manager.items[0].status == .failed)
        #expect(manager.items[0].error != nil)
        #expect(manager.items[1].status == .paused)
    }

    @Test @MainActor
    func restoresInterruptedTaskAndHandlesIgnoredRange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("requests.log")

        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import sys, time
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        content = bytes(range(256)) * 8192
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requested = self.headers.get('Range', '')
                with open(sys.argv[1], 'a') as log:
                    log.write(self.path + ' ' + requested + '\\n')
                start = int(requested[6:-1]) if requested.startswith('bytes=') and requested.endswith('-') else 0
                partial = start > 0 and self.path == '/range' and self.headers.get('If-Range') == '"v1"'
                if not partial:
                    start = 0
                self.send_response(206 if partial else 200)
                self.send_header('ETag', '"v1"')
                self.send_header('Content-Length', str(len(content) - start))
                if partial:
                    self.send_header('Content-Range', f'bytes {start}-{len(content)-1}/{len(content)}')
                self.end_headers()
                try:
                    for i in range(start, len(content), 16384):
                        self.wfile.write(content[i:i+16384])
                        self.wfile.flush()
                        time.sleep(0.002)
                except (BrokenPipeError, ConnectionResetError):
                    pass
            def log_message(self, format, *args):
                pass
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """, log.path]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var line = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            line.append(byte)
        }
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))

        for endpoint in ["range", "ignore"] {
            let directory = root.appendingPathComponent(endpoint)
            let state = directory.appendingPathComponent("state")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let first = DownloadManager(stateDirectory: state)
            first.directory = directory
            #expect(first.add("http://127.0.0.1:\(port)/\(endpoint)"))
            for _ in 0..<200 {
                if first.items[0].received > 0 { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(first.items[0].received > 0)
            let activeState = try Data(contentsOf: state.appendingPathComponent("tasks.json"))
            var quitCompleted = false
            var quitError: String?
            if endpoint == "range" {
                first.pauseForTermination { error in
                    quitError = error
                    quitCompleted = true
                }
                #expect(first.isPreparingToQuit)
                #expect(!first.add("https://example.com/another"))
            } else {
                first.pause(first.items[0].id)
            }
            for _ in 0..<200 {
                if first.items[0].status != .pausing { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(first.items[0].status == .paused)
            if endpoint == "range" {
                #expect(quitCompleted)
                #expect(quitError == nil)
                let saved = try Data(contentsOf: state.appendingPathComponent("tasks.json"))
                #expect(try JSONDecoder().decode([DownloadItem].self, from: saved)[0].status == .paused)
            }
            let partialSize = first.items[0].received
            #expect(partialSize > 0 && partialSize < 2_097_152)

            try activeState.write(to: state.appendingPathComponent("tasks.json"), options: .atomic)
            let restored = DownloadManager(stateDirectory: state)
            #expect(restored.items.count == 1)
            #expect(restored.items[0].status == .paused)
            #expect(restored.items[0].received == partialSize)
            restored.availableDiskSpace = { _ in 2_097_152 - partialSize }
            restored.resume(restored.items[0].id)
            if endpoint == "ignore" {
                for _ in 0..<300 {
                    if restored.items[0].status == .paused { break }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                #expect(restored.items[0].status == .paused)
                #expect(restored.items[0].error?.contains("磁盘空间不足") == true)
                #expect(try Data(contentsOf: restored.items[0].partialURL).count == partialSize)
                restored.availableDiskSpace = { _ in 2_097_152 }
                restored.resume(restored.items[0].id)
            }
            for _ in 0..<300 {
                if restored.items[0].status == .completed || restored.items[0].status == .failed { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(restored.items[0].status == .completed, "\(restored.items[0].error ?? "")")
            let destination = try #require(restored.items[0].destination)
            let data = try Data(contentsOf: destination)
            #expect(data.count == 2_097_152)
            #expect(data == Data((0..<8192).flatMap { _ in (0...255).map(UInt8.init) }))
            let requests = try String(contentsOf: log, encoding: .utf8)
            #expect(requests.contains("/\(endpoint) bytes=\(partialSize)-"))
        }
    }
}
