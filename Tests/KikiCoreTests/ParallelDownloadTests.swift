import Foundation
import Testing
@testable import KikiDownloader

struct ParallelDownloadTests {
    private struct Streams {
        var adaptive = AdaptiveCloudConcurrency(maximum: 8)
        var time = 0.0
        var written = [Int64](repeating: 0, count: 8)

        mutating func round(_ speeds: [Int64], limited: Bool = false) -> Int? {
            time += 1
            for (id, speed) in speeds.enumerated() { written[id] += speed }
            let bytes = Dictionary(uniqueKeysWithValues: speeds.indices.map { ($0, written[$0]) })
            return adaptive.sample(time: time, bytes: bytes, limited: limited)
        }
    }

    private let healthy = [Int64](repeating: 1_000, count: 8)
    private let halfStalled: [Int64] = [1_000, 1_000, 1_000, 1_000, 0, 0, 0, 0]

    private func throttled() -> Streams {
        var streams = Streams()
        for _ in 0..<5 { #expect(streams.round(healthy) == nil) }
        #expect(streams.round(halfStalled) == nil)
        #expect(streams.round(halfStalled) == 4)
        return streams
    }

    @Test
    func adaptiveCloudConcurrencyIgnoresUniformSlowdownAndFileTail() {
        var streams = Streams()
        for _ in 0..<5 { #expect(streams.round(healthy) == nil) }
        for _ in 0..<5 { #expect(streams.round(healthy.map { $0 / 10 }) == nil) }
        for _ in 0..<5 { #expect(streams.round([1_000, 0]) == nil) }
    }

    @Test
    func adaptiveCloudConcurrencyRestoresImprovedTrialAndCoolsDown() {
        var streams = throttled()
        #expect(streams.round([1_500, 1_500, 1_500, 1_500]) == nil)
        #expect(streams.round([1_500, 1_500, 1_500, 1_500]) == nil)
        #expect(streams.round([1_500, 1_500, 1_500, 1_500]) == 8)
        for _ in 0..<5 { #expect(streams.round(halfStalled) == nil) }
        #expect((0..<4).compactMap { _ in streams.round(halfStalled) }.first == 4)
    }

    @Test
    func adaptiveCloudConcurrencyHalvesAgainWhenUnchangedAndUndoesWorseTrial() {
        var unchanged = throttled()
        for _ in 0..<3 { #expect(unchanged.round([2_000, 2_000, 0, 0]) == nil) }
        #expect(unchanged.round([2_000, 2_000, 0, 0]) == 2)
        #expect(unchanged.round(healthy, limited: true) == 8)

        var worse = throttled()
        for _ in 0..<2 { #expect(worse.round([500, 500, 0, 0]) == nil) }
        #expect(worse.round([500, 500, 0, 0]) == 8)
        #expect(worse.round(halfStalled) == nil)
    }

    @Test
    func connectionHealthMonitorRetiresOnlyConnectionsThatStallAlone() {
        var monitor = ConnectionHealthMonitor()
        for _ in 0..<5 { #expect(monitor.sample(progress: [0: 0, 1: 0], rounds: 3).isEmpty) }
        for _ in 0..<2 { #expect(monitor.sample(progress: [0: 0, 1: 10], rounds: 3).isEmpty) }
        #expect(monitor.sample(progress: [0: 0, 1: 10], rounds: 3) == [0])
        #expect(monitor.sample(progress: [0: 0, 1: 10], rounds: 3).isEmpty)
    }

    @Test
    func connectionClimberKeepsOnlyRampsThatRaiseSpeed() {
        #expect([1, 4, 128, 2_048].map { initialConnectionCount(limit: $0) } == [1, 4, 22, 90])

        var climber = ConnectionClimber(maximum: 128)
        var time = 0.0
        var total: Int64 = 0
        func step(_ speed: Int64, suspended: Bool = false) -> Int {
            time += 2
            total += speed * 2
            _ = climber.sample(time: time, total: total, active: 128, suspended: suspended)
            return climber.count
        }
        let ramp = [100, 100, 100].map { step($0) }
        #expect(ramp == [22, 22, 44])
        // A faster trial is kept and the next one starts.
        let kept = [200, 200, 200, 200].map { step($0) }
        #expect(kept == [44, 44, 44, 88])
        // No improvement goes back and cools down.
        let undone = [200, 200, 200, 200].map { step($0) }
        #expect(undone == [88, 88, 44, 44])

        var suspended = ConnectionClimber(maximum: 128)
        for round in 1...3 {
            _ = suspended.sample(time: Double(round * 2), total: Int64(round * 200), active: 128, suspended: false)
        }
        #expect(suspended.count == 44)
        let reverted = suspended.sample(time: 8, total: 800, active: 128, suspended: true)
        #expect(reverted)
        #expect(suspended.count == 22)
    }

    @Test
    func connectionClimberShrinksWhenIdleOrFailingAndProbesBandwidthOnHTTP2() {
        var idle = ConnectionClimber(maximum: 128)
        for round in 1...2 {
            _ = idle.sample(time: Double(round * 2), total: Int64(round * 200), active: 0, suspended: false)
        }
        #expect(idle.count == 22)
        for round in 3...5 {
            _ = idle.sample(time: Double(round * 2), total: Int64(round * 200), active: 2, suspended: false)
        }
        #expect(idle.count == 11)

        var failing = ConnectionClimber(maximum: 128)
        let shrunk = (0..<5).map { _ in failing.connectionFailed(time: 10) }
        #expect(shrunk == [false, false, false, false, true])
        #expect(failing.count == 11)

        var multiplexed = ConnectionClimber(maximum: 128)
        for round in 1...3 {
            _ = multiplexed.sample(time: Double(round * 2), total: Int64(round * 200), active: 128,
                                   suspended: false, multiplexed: true)
        }
        #expect(multiplexed.count == 33)
    }

    @Test
    func clipboardDetectorOnlyReportsNewlyCopiedShares() {
        var detector = ClipboardShareDetector()
        let link = "链接：https://pan.quark.cn/s/abc123def456 提取码：a1b2"
        #expect(detector.detect(changeCount: 1, enabled: true, text: { link }) == nil)
        #expect(detector.detect(changeCount: 2, enabled: false, text: { link }) == nil)
        #expect(detector.detect(changeCount: 2, enabled: true, text: { link }) == nil)
        #expect(detector.detect(changeCount: 3, enabled: true, text: { "普通文字" }) == nil)
        #expect(detector.detect(changeCount: 4, enabled: true, text: { link })?.reference.passcode == "a1b2")
        #expect(detector.detect(changeCount: 5, enabled: true, text: { link }) == nil)
    }

    @Test
    func streamBudgetHalvesOnErrorsRecoversAndFollowsTheSpeedLimit() {

        var budget = StreamBudget(perConnection: 8)
        budget.connectionFailed(time: 10)
        budget.connectionFailed(time: 11)
        #expect(budget.perConnection == 4)
        budget.recover(time: 11)
        #expect(budget.perConnection == 4)
        budget.recover(time: 12)
        #expect(budget.perConnection == 8)
        budget.pace(speed: 200, limit: 100)
        #expect(budget.perConnection == 4)
        budget.pace(speed: 50, limit: 100)
        #expect(budget.perConnection == 8)
        var paced = StreamBudget(perConnection: 8)
        paced.pace(speed: 200, limit: 100)
        paced.recover(time: 0)
        #expect(paced.perConnection == 8)
    }

    @Test
    func slowConnectionMonitorRequiresSustainedDifferenceAndResetsWhenLimited() {
        var monitor = SlowConnectionMonitor()
        for round in 0...4 {
            #expect(monitor.sample(time: Double(round * 2),
                                   bytes: [1: Int64(round * 1_000), 2: Int64(round * 400_000)],
                                   limited: false).isEmpty)
        }
        #expect(monitor.sample(time: 10, bytes: [1: 5_000, 2: 2_000_000], limited: false) == [1])
        #expect(monitor.sample(time: 12, bytes: [1: 6_000, 2: 2_400_000], limited: true).isEmpty)
        #expect(monitor.sample(time: 14, bytes: [1: 7_000, 2: 2_800_000], limited: false).isEmpty)

        var uniformlySlow = SlowConnectionMonitor()
        for round in 0...8 {
            #expect(uniformlySlow.sample(time: Double(round * 2),
                                          bytes: [1: Int64(round * 1_000), 2: Int64(round * 2_000)],
                                          limited: false).isEmpty)
        }
    }

    @Test
    func linkPoolSpeedMonitorRequiresWarmupAndSustainedSlowdown() {
        var monitor = LinkPoolSpeedMonitor(floor: 1_000)
        let samples: [(TimeInterval, Int64, Bool)] = [
            (0, 0, false), (2, 4_000, false), (10, 4_000, false), (12, 4_000, false),
            (14, 4_000, false), (16, 4_000, false), (18, 8_000, true),
            (30, 8_000, false), (32, 8_000, false), (34, 8_000, false)
        ]
        let results = samples.map { monitor.sample(time: $0.0, bytes: $0.1, limited: $0.2) }
        #expect(results == [false, false, false, false, false, true, false, false, false, false])
    }

    @Test
    func globalRateLimiterSharesRateAndHandlesLargeCallbacks() async {
        let limiter = GlobalDownloadRateLimiter()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = session.dataTask(with: URL(string: "https://example.test/first")!)
        let second = session.dataTask(with: URL(string: "https://example.test/second")!)
        limiter.setRate(10_000)
        let started = ProcessInfo.processInfo.systemUptime
        async let a: Bool = withCheckedContinuation { continuation in
            limiter.wait(for: first, bytes: 15_000) { continuation.resume(returning: $0) }
        }
        async let b: Bool = withCheckedContinuation { continuation in
            limiter.wait(for: second, bytes: 10_000) { continuation.resume(returning: $0) }
        }
        let results = await (a, b)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(results.0 && results.1)
        #expect(elapsed >= 1.8)
        #expect(elapsed < 8.0)
    }

    @Test
    func globalRateLimiterReleasesCancelledAndUnlimitedRequests() async {
        let limiter = GlobalDownloadRateLimiter()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let cancelled = session.dataTask(with: URL(string: "https://example.test/cancel")!)
        let unlimited = session.dataTask(with: URL(string: "https://example.test/unlimited")!)
        limiter.setRate(1)
        async let cancelledResult: Bool = withCheckedContinuation { continuation in
            limiter.wait(for: cancelled, bytes: 10_000) { continuation.resume(returning: $0) }
            limiter.cancel(cancelled)
        }
        #expect(await !cancelledResult)
        async let unlimitedResult: Bool = withCheckedContinuation { continuation in
            limiter.wait(for: unlimited, bytes: 10_000) { continuation.resume(returning: $0) }
            limiter.setRate(0)
        }
        #expect(await unlimitedResult)
    }

    @Test(.serialized) @MainActor
    func rateLimitWorksWithHTTPAndParallelPauseResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                total = 4194304 if self.path == '/range' else 6291456 if self.path == '/speed' else 60000
                header = self.headers.get('Range', '')
                if self.path == '/range' and header.startswith('bytes='):
                    start, end = map(int, header[6:].split('-'))
                    self.send_response(206)
                    self.send_header('Content-Range', f'bytes {start}-{end}/{total}')
                    self.send_header('ETag', '"v1"')
                else:
                    start, end = 0, total - 1
                    self.send_response(200)
                self.send_header('Content-Length', str(end - start + 1))
                self.end_headers()
                try:
                    self.wfile.write(b'x' * (end - start + 1))
                except (BrokenPipeError, ConnectionResetError):
                    pass
            def log_message(self, format, *args): pass
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        var line = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
            line.append(byte)
        }
        let port = try #require(Int(String(decoding: line, as: UTF8.self)))
        let manager = DownloadManager(stateDirectory: root.appendingPathComponent("state"))
        manager.directory = root
        manager.setDiskMedia(.ssd)
        var settings = manager.networkSettings
        settings.maxTotalSpeedBytesPerSecond = 50_000
        manager.setNetworkSettings(settings)
        let started = ProcessInfo.processInfo.systemUptime
        #expect(manager.add("http://127.0.0.1:\(port)/first"))
        #expect(manager.add("http://127.0.0.1:\(port)/second"))
        for _ in 0..<1_000 {
            if manager.items.count == 2, manager.items.allSatisfy({ $0.status == .completed || $0.status == .failed }) {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(manager.items.allSatisfy { $0.status == .completed })
        #expect(ProcessInfo.processInfo.systemUptime - started >= 1.7)
        for item in manager.items {
            #expect(try Data(contentsOf: #require(item.destination)) == Data(repeating: 120, count: 60_000))
        }

        settings.maxTotalSpeedBytesPerSecond = 2_097_152
        manager.setNetworkSettings(settings)
        let speedStarted = ProcessInfo.processInfo.systemUptime
        #expect(manager.add("http://127.0.0.1:\(port)/speed"))
        let speedID = try #require(manager.items.first?.id)
        for _ in 0..<1_000 {
            if let item = manager.items.first(where: { $0.id == speedID }),
               item.status == .completed || item.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let speedItem = try #require(manager.items.first(where: { $0.id == speedID }))
        let speedElapsed = ProcessInfo.processInfo.systemUptime - speedStarted
        #expect(speedItem.status == .completed, "\(speedItem.error ?? "")")
        #expect(speedElapsed >= 2.3 && speedElapsed < 8, "elapsed: \(speedElapsed)")
        #expect(try Data(contentsOf: #require(speedItem.destination)) == Data(repeating: 120, count: 6_291_456))

        settings.maxTotalSpeedBytesPerSecond = 1_024
        manager.setNetworkSettings(settings)
        #expect(manager.add("http://127.0.0.1:\(port)/range"))
        let id = try #require(manager.items.first?.id)
        for _ in 0..<1_000 {
            if let item = manager.items.first(where: { $0.id == id }),
               item.sharedStorage == true && item.received > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let active = try #require(manager.items.first(where: { $0.id == id }))
        #expect(active.sharedStorage == true)
        #expect(active.received > 0)
        let pauseStarted = ProcessInfo.processInfo.systemUptime
        manager.pause(id)
        for _ in 0..<200 {
            if manager.items.first(where: { $0.id == id })?.status == .paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(manager.items.first(where: { $0.id == id })?.status == .paused)
        #expect(ProcessInfo.processInfo.systemUptime - pauseStarted < 2)
        settings.maxTotalSpeedBytesPerSecond = 0
        manager.setNetworkSettings(settings)
        manager.setDownloadStorageSettings(DownloadStorageSettings(strictVerify: true))
        manager.resume(id)
        for _ in 0..<1_000 {
            if let item = manager.items.first(where: { $0.id == id }),
               item.status == .completed || item.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let completed = try #require(manager.items.first(where: { $0.id == id }))
        #expect(completed.status == .completed, "\(completed.error ?? "")")
        #expect(completed.notice?.contains("未完成哈希校验") == true)
        #expect(try Data(contentsOf: #require(completed.destination)) == Data(repeating: 120, count: 4_194_304))
        manager.setDownloadStorageSettings(DownloadStorageSettings(strictVerify: false))

        settings.maxTotalSpeedBytesPerSecond = 1_024
        manager.setNetworkSettings(settings)
        #expect(manager.add("http://127.0.0.1:\(port)/range"))
        let cancelledID = try #require(manager.items.first?.id)
        for _ in 0..<1_000 {
            if let item = manager.items.first(where: { $0.id == cancelledID }),
               item.sharedStorage == true && item.received > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancelling = try #require(manager.items.first(where: { $0.id == cancelledID }))
        #expect(cancelling.sharedStorage == true && cancelling.received > 0)
        let cancelStarted = ProcessInfo.processInfo.systemUptime
        manager.cancel(cancelledID)
        for _ in 0..<200 {
            if manager.items.first(where: { $0.id == cancelledID })?.status == .cancelled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(manager.items.first(where: { $0.id == cancelledID })?.status == .cancelled)
        #expect(ProcessInfo.processInfo.systemUptime - cancelStarted < 2)
        #expect(!FileManager.default.fileExists(atPath: cancelling.partialURL.path))
    }

    @Test(arguments: [2, 4, 8]) @MainActor
    func playbackPrioritySurvivesPauseAndResume(connections: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process()
        let output = Pipe()
        let log = root.appendingPathComponent("requests")
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import sys, time, threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        total = 16 * 1024 * 1024
        block = bytes(range(256)) * 64
        release = threading.Event()
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requested = self.headers.get('Range', '')
                start, end = map(int, requested[6:].split('-'))
                self.send_response(206)
                self.send_header('ETag', '"v1"')
                self.send_header('Content-Length', str(end - start + 1))
                self.send_header('Content-Range', f'bytes {start}-{end}/{total}')
                self.end_headers()
                with open(sys.argv[1], 'a') as log:
                    log.write(requested + '\\n')
                if start == 14000123 and end == 14065658:
                    release.set()
                try:
                    for offset in range(start, end + 1, len(block)):
                        size = min(len(block), end + 1 - offset)
                        rotated = offset % 256
                        self.wfile.write((block[rotated:] + block[:rotated])[:size])
                        self.wfile.flush()
                        if requested != 'bytes=0-0' and start != 5242999:
                            release.wait(timeout=15)
                        if requested != 'bytes=0-0': time.sleep(0.005)
                except (BrokenPipeError, ConnectionResetError):
                    pass
            def log_message(self, format, *args): pass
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
        let state = root.appendingPathComponent("state")
        let manager = DownloadManager(stateDirectory: state)
        manager.directory = root
        manager.setPerformance(DownloadPerformance(connections: connections))
        #expect(manager.add("http://127.0.0.1:\(port)/video.mp4"))
        for _ in 0..<500 {
            if manager.items.first?.sharedStorage == true, (manager.items.first?.received ?? 0) > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let item = try #require(manager.items.first)
        #expect(item.sharedStorage == true)
        let offset: Int64 = 5_242_999
        let initialRequestCount = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count
        let stream = PlaybackStream(item: item) { offset in
            DispatchQueue.main.async { manager.prioritizePlayback(item.id, offset: offset) }
        }
        let reading = Task.detached {
            var bytes = [UInt8](repeating: 0, count: 128)
            let count = try bytes.withUnsafeMutableBytes {
                try stream.read(at: offset, into: $0.baseAddress!, maximum: $0.count)
            }
            return Array(bytes.prefix(count))
        }
        defer { stream.stop() }
        var available = false
        for _ in 0..<300 {
            if try DownloadPlaybackRanges.read(for: item, at: offset, maximum: 1) != nil {
                available = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(available)
        #expect(try await reading.value == (0..<128).map { UInt8((Int(offset) + $0) % 256) })
        let ranges = try SharedParallelStorage.readRanges(item: item, segments: try #require(item.segments))
        #expect(ranges.contains { $0.start == offset })
        let requests = try String(contentsOf: log, encoding: .utf8)
        #expect(requests.contains("bytes=\(offset)-"))
        let windowRequests = requests.split(separator: "\n").dropFirst(initialRequestCount).compactMap { line -> (Int64, Int64)? in
            guard line.hasPrefix("bytes=") else { return nil }
            let bounds = line.dropFirst(6).split(separator: "-")
            guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return nil }
            return (start, end)
        }.filter { $0.0 >= offset && $0.0 < 8 * 1024 * 1024 }
        #expect(windowRequests.count >= (connections == 4 ? 2 : 1))
        #expect(windowRequests.allSatisfy { $0.1 - $0.0 + 1 <= 1_048_576 })
        let probe: Int64 = 14_000_123
        manager.prioritizePlayback(item.id, offset: probe, probeEnd: probe + 65_535)
        var probeRequested = false
        for _ in 0..<300 {
            if try String(contentsOf: log, encoding: .utf8).contains("bytes=\(probe)-\(probe + 65_535)") {
                probeRequested = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(probeRequested)
        manager.pause(item.id)
        for _ in 0..<500 {
            if manager.items.first?.status == .paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(manager.items.first?.status == .paused)
        let saved = try #require(manager.items.first).received
        let restored = DownloadManager(stateDirectory: state)
        #expect(restored.items.first?.received == saved)
        restored.resume(item.id)
        for _ in 0..<1_000 {
            if restored.items.first?.status == .completed || restored.items.first?.status == .failed { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let finished = try #require(restored.items.first)
        #expect(finished.status == .completed, "\(finished.error ?? "")")
        let destination = try #require(finished.destination)
        let block = Data((0...255).map(UInt8.init))
        var expected = Data()
        for _ in 0..<65_536 { expected.append(block) }
        #expect(try Data(contentsOf: destination) == expected)
    }

    @Test @MainActor
    func parallelResumeAndFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("requests.log")
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        import sys, time, threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        original = bytes(range(256)) * 32768
        changed = bytes(reversed(range(256))) * 32768
        active = {}
        lock = threading.Lock()
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requested = self.headers.get('Range', '')
                probe = requested == 'bytes=0-0'
                content = changed if self.path == '/changed' and not probe else original
                etag = '"v2"' if content is changed else '"v1"'
                partial = bool(requested) and self.path != '/single' and not (
                    self.path == '/fallback' and not probe)
                start, end = 0, len(content) - 1
                if partial:
                    first, last = requested[6:].split('-')
                    start = int(first)
                    end = int(last) if last else end
                self.send_response(206 if partial else 200)
                if self.path != '/no-validator':
                    self.send_header('ETag', etag)
                self.send_header('Content-Length', str(end - start + 1))
                if partial:
                    reported = start + 1 if self.path == '/bad-range' and not probe else start
                    self.send_header('Content-Range', f'bytes {reported}-{end}/{len(content)}')
                self.end_headers()
                with lock:
                    active[self.path] = active.get(self.path, 0) + 1
                    with open(sys.argv[1], 'a') as log:
                        log.write(f'{self.path} {requested or "none"} {active[self.path]}\\n')
                finished = False
                try:
                    for i in range(start, end + 1, 16384):
                        if i + 16384 > end:
                            with lock:
                                active[self.path] -= 1
                            finished = True
                        self.wfile.write(content[i:min(i+16384, end+1)])
                        self.wfile.flush()
                        if not finished and not (probe and partial):
                            time.sleep(0.004)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                finally:
                    if not finished:
                        with lock:
                            active[self.path] -= 1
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
        let original = Data((0..<32768).flatMap { _ in (0...255).map(UInt8.init) })
        let changed = Data((0..<32768).flatMap { _ in (0...255).reversed().map(UInt8.init) })
        var times: [String: TimeInterval] = [:]

        for endpoint in ["full", "single", "resume", "legacy", "legacy-2", "cap-1", "cap-2", "cap-8", "cap-hdd",
                         "fallback", "changed", "bad-range", "no-validator", "cancel"] {
            let directory = root.appendingPathComponent(endpoint)
            let state = directory.appendingPathComponent("state")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if endpoint.hasPrefix("legacy") {
                try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
                var legacy = DownloadItem(id: UUID(), url: URL(string: "http://127.0.0.1:\(port)/\(endpoint)")!,
                                          directory: directory, name: "legacy")
                legacy.status = .paused
                legacy.validator = "\"v1\""
                legacy.expected = Int64(original.count)
                legacy.segments = (0..<4).map {
                    DownloadSegment(start: Int64($0) * 2_097_152, end: Int64($0 + 1) * 2_097_152 - 1)
                }
                for index in 0..<4 {
                    let start = index * 2_097_152
                    try original.subdata(in: start..<(start + 32_768)).write(to: legacy.segmentURL(index))
                }
                try JSONEncoder().encode([legacy]).write(to: state.appendingPathComponent("tasks.json"))
            }
            let first = DownloadManager(stateDirectory: state)
            first.directory = directory
            if endpoint == "legacy-2" || endpoint == "cap-2" {
                first.setPerformance(DownloadPerformance(connections: 2))
            } else if endpoint == "cap-1" {
                first.setPerformance(DownloadPerformance(connections: 1))
            } else if endpoint == "cap-8" {
                first.setPerformance(DownloadPerformance(connections: 8))
            } else if endpoint == "cap-hdd" {
                first.detectDiskMedia = { _, _ in .init(physicalDisks: ["test-disk"], isHDD: true) }
                first.setPerformance(DownloadPerformance(connections: 16))
                var settings = first.networkSettings
                settings.hddConnectionLimit = 8
                first.setNetworkSettings(settings)
            }
            var started = Date()
            if endpoint.hasPrefix("legacy") {
                #expect(first.items[0].received == 4 * 32_768)
                #expect(first.items[0].sharedStorage == nil)
                first.availableDiskSpace = { _ in Int64(original.count) }
                first.resume(first.items[0].id)
                for _ in 0..<500 {
                    if first.items[0].status == .paused { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                #expect(first.items[0].status == .paused)
                #expect(first.items[0].error?.contains("磁盘空间不足") == true)
                first.availableDiskSpace = { _ in Int64(original.count * 2 - 4 * 32_768) }
                first.resume(first.items[0].id)
            } else {
                if endpoint == "full" { first.availableDiskSpace = { _ in Int64(original.count - 1) } }
                #expect(first.add("http://127.0.0.1:\(port)/\(endpoint)"))
                if endpoint == "full" {
                    for _ in 0..<500 {
                        if first.items[0].status == .paused { break }
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    #expect(first.items[0].status == .paused)
                    #expect(first.items[0].error?.contains("磁盘空间不足") == true)
                    #expect(first.items[0].segments == nil)
                    first.availableDiskSpace = { _ in Int64(original.count) }
                    started = Date()
                    first.resume(first.items[0].id)
                }
            }
            var manager = first
            if endpoint == "resume" || endpoint == "cancel" {
                for _ in 0..<500 {
                    if first.items[0].segments != nil && first.items[0].received > 0 { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                #expect(first.items[0].segments?.count == 4)
                #expect(first.items[0].received > 0)
                #expect(first.items[0].sharedStorage == true)
                if endpoint == "cancel" {
                    first.cancel(first.items[0].id)
                    for _ in 0..<500 {
                        if first.items[0].status == .cancelled || first.items[0].status == .failed { break }
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    #expect(first.items[0].status == .cancelled, "\(first.items[0].error ?? "")")
                    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    #expect(!names.contains { $0.hasPrefix(".kiki-") })
                    continue
                }
                var paused = false
                first.pauseForTermination { error in
                    #expect(error == nil)
                    paused = true
                }
                for _ in 0..<500 {
                    if paused { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                #expect(paused)
                #expect(first.items[0].status == .paused)
                let saved = first.items[0].received
                #expect(FileManager.default.fileExists(atPath: first.items[0].checkpointURL.path))
                #expect(!FileManager.default.fileExists(atPath: first.items[0].segmentURL(0).path))
                manager = DownloadManager(stateDirectory: state)
                #expect(manager.items[0].status == .paused)
                #expect(manager.items[0].received == saved)
                manager.resume(manager.items[0].id)
            }
            for _ in 0..<1_000 {
                if manager.items[0].status == .completed || manager.items[0].status == .failed { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            times[endpoint] = Date().timeIntervalSince(started)
            #expect(manager.items[0].status == .completed, "\(manager.items[0].error ?? "")")
            let destination = try #require(manager.items[0].destination)
            #expect(try Data(contentsOf: destination) == (endpoint == "changed" ? changed : original))
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(!names.contains { $0.hasPrefix(".kiki-") })
            if endpoint == "full" { #expect(manager.items[0].notice?.contains("4 路") == true) }
            if endpoint == "fallback" || endpoint == "changed" || endpoint == "bad-range" {
                #expect(manager.items[0].notice?.contains("单连接") == true)
            }
        }
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        let full = lines.filter { $0.hasPrefix("/full ") }
        let peak = full.compactMap { Int($0.split(separator: " ").last ?? "") }.max()
        #expect(peak == 4)
        #expect(full.filter { $0.contains("bytes=") && !$0.contains("bytes=0-0 ") }.count == 4)
        for (endpoint, limit) in [("cap-1", 1), ("cap-2", 2), ("cap-8", 8), ("cap-hdd", 8), ("legacy-2", 2)] {
            let requests = lines.filter { $0.hasPrefix("/\(endpoint) ") && !$0.contains("bytes=0-0 ") }
            let measured = try #require(requests.compactMap { Int($0.split(separator: " ").last ?? "") }.max())
            #expect(measured <= limit, "\(endpoint): peak \(measured)")
            #expect(measured == limit, "\(endpoint): peak \(measured)")
        }
        let parallelTime = try #require(times["full"])
        let singleTime = try #require(times["single"])
        #expect(parallelTime < singleTime * 0.8, "parallel=\(parallelTime)s single=\(singleTime)s")
    }

    @Test @MainActor
    func performanceSettingsPersistAndValidate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = DownloadManager(stateDirectory: directory)
        #expect(manager.performance == DownloadPerformance())
        for (tier, ceiling) in [(DownloadPerformanceTier.standard, 512), (.boost, 1024), (.overload, 2048)] {
            manager.setPerformance(DownloadPerformance(tier: tier, connections: ceiling))
            #expect(manager.performance.connections == ceiling)
            #expect(manager.performanceError == nil)
            manager.setPerformance(DownloadPerformance(tier: tier, connections: ceiling + 1))
            #expect(manager.performance.connections == ceiling)
            #expect(manager.performanceError != nil)
        }
        let restored = DownloadManager(stateDirectory: directory)
        #expect(restored.performance == DownloadPerformance(tier: .overload, connections: 2048))
        restored.setPerformance(DownloadPerformance(tier: .standard, connections: 512))
        #expect(DownloadManager(stateDirectory: directory).performance.connections == 512)
        restored.setPerformance(DownloadPerformance(connections: 0))
        #expect(restored.performance.connections == 512)
        #expect(restored.performanceError != nil)
    }

    @Test
    func loweringPerformanceTierClampsPerProviderAndDirectLimits() {
        let value = DownloadPerformance(tier: .overload, connections: 1024, directConnections: 2048,
                                        providerConnections: ["quark": 1024, "uc": 32])
        let result = value.selecting(.standard)
        #expect(result.isValid)
        #expect(result.connections == 512)
        #expect(result.directConnections == 512)
        #expect(result.providerConnections == ["quark": 512, "uc": 32])
    }

    @Test
    func diskMediaOverrideAndUnknownDetection() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(!DiskMediaDetector.treatsAsHDD(missing, mode: .ssd))
        #expect(DiskMediaDetector.treatsAsHDD(missing, mode: .hdd))
        #expect(DiskMediaDetector.treatsAsHDD(missing, mode: .auto))
    }

    @Test
    func diskIdentityGroupsPhysicalStoresConservatively() {
        let stores: [[String: Any]] = [
            ["APFSPhysicalStore": "disk0s2"], ["APFSPhysicalStore": "disk0s3"],
            ["APFSPhysicalStore": "disk2s1"]
        ]
        let properties: [String: Any] = [
            "FilesystemName": "APFS", "BusProtocol": "USB", "APFSPhysicalStores": stores
        ]
        #expect(DiskMediaDetector.physicalDisks(in: properties) == ["disk0", "disk2"])
        #expect(DiskMediaDetector.physicalDisks(in: [
            "FilesystemName": "APFS", "BusProtocol": "USB", "ParentWholeDisk": "disk8"
        ]) == nil)
        #expect(DiskMediaDetector.physicalDisks(in: [
            "BusProtocol": "Disk Image", "ParentWholeDisk": "disk8"
        ]) == nil)
        #expect(DiskMediaDetector.physicalDisks(in: [
            "BusProtocol": "USB", "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s1"], [:]]
        ]) == nil)
        #expect(DiskMediaDetector.physicalDisks(in: [
            "BusProtocol": "USB", "APFSPhysicalStores": ["invalid"], "ParentWholeDisk": "disk0"
        ]) == nil)
        #expect(DiskMediaDetector.physicalDisks(in: [
            "BusProtocol": "USB", "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s"]]
        ]) == nil)
        #expect(DiskMediaDetector.physicalDisks(in: [
            "BusProtocol": "USB", "ParentWholeDisk": "disk7"
        ]) == ["disk7"])
    }

    @Test @MainActor
    func storageSettingsPersistAndRejectInvalidValues() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = DownloadManager(stateDirectory: directory)
        manager.setDownloadStorageSettings(DownloadStorageSettings(bufferMegabytes: 256, autoClean: false,
                                                                  strictVerify: true))
        let restored = DownloadManager(stateDirectory: directory)
        #expect(restored.downloadStorageSettings == DownloadStorageSettings(bufferMegabytes: 256, autoClean: false,
                                                                            strictVerify: true))
        restored.setDownloadStorageSettings(DownloadStorageSettings(bufferMegabytes: 42, autoClean: true,
                                                                    strictVerify: false))
        #expect(restored.downloadStorageSettings == DownloadStorageSettings(bufferMegabytes: 256, autoClean: false,
                                                                            strictVerify: true))
        #expect(restored.downloadStorageSettingsError != nil)
        try Data("invalid".utf8).write(to: directory.appendingPathComponent("download-storage-settings.json"))
        let invalid = DownloadManager(stateDirectory: directory)
        #expect(invalid.downloadStorageSettingsError != nil)
        #expect(!invalid.downloadStorageSettings.autoClean)
    }

    @Test @MainActor
    func storageSettingsDecodeBeforeStrictVerificationWasAdded() throws {
        let json = #"{"bufferMegabytes":256,"autoClean":false}"#
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(json.utf8).write(to: directory.appendingPathComponent("download-storage-settings.json"))
        let manager = DownloadManager(stateDirectory: directory)
        let settings = manager.downloadStorageSettings
        #expect(settings.bufferMegabytes == 256)
        #expect(!settings.autoClean)
        #expect(!settings.strictVerify)
        #expect(manager.downloadStorageSettingsError == nil)
    }

    @Test
    func networkSettingsRetainOtherValuesFromLegacyLinkPoolConfigurations() throws {
        for (linkPool, expected) in [("", false), (#","linkPoolEnabled":true"#, true)] {
            let json = """
            {"simultaneousTasks":2,"hddConnectionLimit":64,"maxTotalSpeedBytesPerSecond":123,
             "followSystemProxy":false\(linkPool)}
            """
            let settings = try JSONDecoder().decode(NetworkDownloadSettings.self, from: Data(json.utf8))
            #expect(settings.simultaneousTasks == 2)
            #expect(settings.hddConnectionLimit == 64)
            #expect(settings.maxTotalSpeedBytesPerSecond == 123)
            #expect(!settings.followSystemProxy)
            #expect(settings.linkPoolEnabled == expected)
            #expect(!settings.linkPoolConfirmed)
        }
    }

    @Test
    func sharedWriteBudgetFlushesWhenAnotherTransferUsesCapacity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let segments = [DownloadSegment(start: 0, end: 3)]
        func item() -> DownloadItem {
            var value = DownloadItem(id: UUID(), url: URL(string: "https://example.com/file")!,
                                     directory: directory, name: "file")
            value.expected = 4
            value.validator = "\"v1\""
            return value
        }
        let firstItem = item()
        let secondItem = item()
        let budget = WriteBufferBudget(bytes: 3)
        let first = try SharedParallelStorage(item: firstItem, segments: segments,
                                              budget: budget, bufferMegabytes: 64)
        let second = try SharedParallelStorage(item: secondItem, segments: segments,
                                               budget: budget, bufferMegabytes: 64)
        try first.append(Data([1, 2]), at: 0)
        try second.append(Data([3, 4]), at: 0)
        #expect(try SharedParallelStorage.readSizes(item: firstItem, segments: segments) == [0])
        #expect(try SharedParallelStorage.readSizes(item: secondItem, segments: segments) == [2])
        try first.close(flushPending: true)
        try second.append(Data([5, 6]), at: 0)
        #expect(try SharedParallelStorage.readSizes(item: secondItem, segments: segments) == [2])
        try second.close(flushPending: true)
        #expect(try Data(contentsOf: secondItem.partialURL) == Data([3, 4, 5, 6]))
        #expect(try SharedParallelStorage.readSizes(item: secondItem, segments: segments) == [4])
    }

    @Test
    func sharedWriteBudgetDistributesCapacityAndUpdatesTaskCount() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let segments = [DownloadSegment(start: 0, end: 5)]
        func item() -> DownloadItem {
            var value = DownloadItem(id: UUID(), url: URL(string: "https://example.com/file")!,
                                     directory: directory, name: "file")
            value.expected = 6
            value.validator = "\"v1\""
            return value
        }
        let firstItem = item()
        let secondItem = item()
        let budget = WriteBufferBudget(bytes: 6, plannedTasks: 2)
        let first = try SharedParallelStorage(item: firstItem, segments: segments,
                                              budget: budget, bufferMegabytes: 64)
        let second = try SharedParallelStorage(item: secondItem, segments: segments,
                                               budget: budget, bufferMegabytes: 64)
        try first.append(Data([1, 2]), at: 0)
        try first.append(Data([3, 4]), at: 0)
        #expect(try SharedParallelStorage.readSizes(item: firstItem, segments: segments) == [2])
        try second.append(Data([5, 6, 7]), at: 0)
        #expect(try SharedParallelStorage.readSizes(item: secondItem, segments: segments) == [0])

        budget.setPlannedTasks(3)
        try second.append(Data([8]), at: 0)
        #expect(try SharedParallelStorage.readSizes(item: secondItem, segments: segments) == [3])
        try first.close(flushPending: true)
        try second.close(flushPending: true)
        #expect(try Data(contentsOf: firstItem.partialURL) == Data([1, 2, 3, 4]))
        #expect(try Data(contentsOf: secondItem.partialURL) == Data([5, 6, 7, 8]))
    }

    @Test
    func sharedWriteBudgetEnforcesPerDiskTaskMaximum() {
        let megabyte = 1024 * 1024
        let budget = WriteBufferBudget(megabytes: 512)
        budget.setPlannedTasks(1)
        for maximum in [32 * megabyte, 64 * megabyte] {
            #expect(!budget.reserve(maximum + 1, owned: 0, taskMaximum: maximum))
            #expect(budget.reserve(maximum, owned: 0, taskMaximum: maximum))
            #expect(!budget.reserve(1, owned: maximum, taskMaximum: maximum))
            budget.release(maximum)
        }
    }

    @Test
    func pan115ConnectionLimitRejectsInvalidAndUsesLowestPositiveValue() throws {
        let urls = [
            URL(string: "https://example.test/a?c=0")!,
            URL(string: "https://example.test/b?c=7&c=3")!
        ]
        #expect(try effectiveConnectionLimit(8, provider: .pan115, urls: urls) == 3)
        #expect(try effectiveConnectionLimit(2, provider: .pan115, urls: urls) == 2)
        #expect(try effectiveConnectionLimit(8, provider: .quark, urls: urls) == 8)
        for query in ["c=-1", "c=bad", "c=", "c"] {
            let url = URL(string: "https://example.test/a?\(query)")!
            #expect(throws: DownloadPerformanceError.self) {
                try effectiveConnectionLimit(8, provider: .pan115, urls: [url])
            }
        }
    }

    @Test
    func sharedCheckpointRestoresOnlyCommittedRanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var item = DownloadItem(id: UUID(), url: URL(string: "https://example.com/file")!,
                                directory: directory, name: "file")
        let segments = [DownloadSegment(start: 0, end: 3), DownloadSegment(start: 4, end: 7)]
        item.expected = 8
        item.validator = "\"v1\""
        item.segments = segments
        item.sharedStorage = true
        let first = try SharedParallelStorage(item: item, segments: segments)
        try first.append(Data([1, 2]), at: 0)
        try first.append(Data([5, 6]), at: 1)
        try first.flush()
        try first.append(Data([3, 4]), at: 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        #expect(throws: (any Error).self) { try first.flush() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try first.close(flushPending: false)
        let extra = try FileHandle(forWritingTo: item.partialURL)
        try extra.seek(toOffset: 2)
        try extra.write(contentsOf: Data([99, 99]))
        try extra.close()

        #expect(try SharedParallelStorage.readSizes(item: item, segments: segments) == [2, 2])
        let resumed = try SharedParallelStorage(item: item, segments: segments)
        try resumed.append(Data([3, 4]), at: 0)
        try resumed.append(Data([7, 8]), at: 1)
        try resumed.close(flushPending: true)
        #expect(try Data(contentsOf: item.partialURL) == Data([1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(try SharedParallelStorage.readSizes(item: item, segments: segments) == [4, 4])
        try FileManager.default.removeItem(at: item.partialURL)
        #expect(throws: (any Error).self) {
            try SharedParallelStorage.readSizes(item: item, segments: segments)
        }
    }

    @Test
    func legacyCheckpointMigratesAndRestoresOutOfOrderRanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var item = DownloadItem(id: UUID(), url: URL(string: "https://example.com/file")!,
                                directory: directory, name: "video.mp4")
        let segments = [DownloadSegment(start: 0, end: 3), DownloadSegment(start: 4, end: 7)]
        item.status = .paused
        item.expected = 8
        item.validator = "\"v1\""
        item.segments = segments
        item.sharedStorage = true
        try Data([1, 2, 0, 0, 5]).write(to: item.partialURL)
        let oldCheckpoint: [String: Any] = [
            "version": 1, "validator": "\"v1\"", "expected": 8,
            "segments": [["start": 0, "end": 3], ["start": 4, "end": 7]],
            "sizes": [2, 1]
        ]
        try JSONSerialization.data(withJSONObject: oldCheckpoint).write(to: item.checkpointURL)
        let storage = try SharedParallelStorage(item: item, segments: segments)
        try storage.append(Data([7, 8]), atOffset: 6, segment: 1)
        #expect(try DownloadPlaybackRanges.read(for: item, at: 6, maximum: 2) == nil)
        try storage.close(flushPending: true)
        let restored = try SharedParallelStorage(item: item, segments: segments)
        #expect(restored.sizes == [2, 3])
        let read = try #require(try DownloadPlaybackRanges.read(for: item, at: 6, maximum: 2))
        #expect(read.offset == 6 && read.length == 2)
        #expect(try DownloadPlaybackRanges.read(for: item, at: 5, maximum: 1) == nil)
        try restored.append(Data([3, 4]), atOffset: 2, segment: 0)
        try restored.append(Data([6]), atOffset: 5, segment: 1)
        try restored.close(flushPending: true)
        #expect(try Data(contentsOf: item.partialURL) == Data([1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(try SharedParallelStorage.readSizes(item: item, segments: segments) == [4, 4])
    }

    @Test @MainActor
    func legacySegmentsRestoreWithoutConversion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var item = DownloadItem(id: UUID(), url: URL(string: "https://example.com/file")!,
                                directory: directory, name: "file")
        item.status = .paused
        item.validator = "\"v1\""
        item.expected = 4_194_304
        item.segments = (0..<4).map {
            DownloadSegment(start: Int64($0) * 1_048_576, end: Int64($0 + 1) * 1_048_576 - 1)
        }
        try Data([1, 2, 3]).write(to: item.segmentURL(0))
        try Data([4, 5]).write(to: item.segmentURL(2))
        try JSONEncoder().encode([item]).write(to: directory.appendingPathComponent("tasks.json"))
        let manager = DownloadManager(stateDirectory: directory)
        #expect(manager.items[0].status == .paused)
        #expect(manager.items[0].received == 5)
        #expect(manager.items[0].sharedStorage == nil)
        #expect(!FileManager.default.fileExists(atPath: item.checkpointURL.path))
    }
}
