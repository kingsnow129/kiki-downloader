import AppKit
import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import KikiDownloader

private final class PlaybackPriorityRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var offsets: [Int64] = []
    private var probes: [(Int64, Int64)] = []

    func record(_ offset: Int64) {
        lock.lock()
        offsets.append(offset)
        lock.unlock()
    }

    func recordProbe(_ offset: Int64, end: Int64) {
        lock.lock()
        probes.append((offset, end))
        lock.unlock()
    }

    var first: Int64? {
        lock.lock()
        defer { lock.unlock() }
        return offsets.first
    }

    var firstProbe: (Int64, Int64)? {
        lock.lock()
        defer { lock.unlock() }
        return probes.first
    }
}

@Suite(.serialized)
@MainActor
struct DownloadPlaybackTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func item(in directory: URL, expected: Int64 = 8) -> DownloadItem {
        DownloadItem(id: UUID(), url: URL(string: "https://example.test/video.mp4")!, directory: directory,
                     name: "video.mp4", status: .paused, expected: expected, validator: "\"v1\"")
    }

    @Test
    func singleConnectionOnlyExposesConfirmedPrefix() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        download.received = 3
        try Data("abcdefgh".utf8).write(to: download.partialURL)
        let read = try #require(try DownloadPlaybackRanges.read(for: download, at: 1, maximum: 100))
        #expect(read.url == download.partialURL && read.offset == 1 && read.length == 2)
        #expect(try DownloadPlaybackRanges.read(for: download, at: 3, maximum: 1) == nil)
        download.received = 9
        #expect(throws: (any Error).self) { try DownloadPlaybackRanges.read(for: download, at: 0, maximum: 1) }
    }

    @Test
    func sharedFileOnlyExposesFlushedRanges() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        let segments = [DownloadSegment(start: 0, end: 3), DownloadSegment(start: 4, end: 7)]
        download.segments = segments
        download.sharedStorage = true
        let storage = try SharedParallelStorage(item: download, segments: segments)
        try storage.append(Data("ef".utf8), at: 1)
        #expect(try DownloadPlaybackRanges.read(for: download, at: 4, maximum: 4) == nil)
        try storage.flush()
        #expect(try DownloadPlaybackRanges.read(for: download, at: 0, maximum: 1) == nil)
        let read = try #require(try DownloadPlaybackRanges.read(for: download, at: 4, maximum: 4))
        #expect(read.url == download.partialURL && read.offset == 4 && read.length == 2)
        #expect(try DownloadPlaybackRanges.read(for: download, at: 6, maximum: 1) == nil)
        try storage.close(flushPending: true)
    }

    @Test
    func legacySegmentsAreReadAtTheirOwnOffsets() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        download.segments = [DownloadSegment(start: 0, end: 3), DownloadSegment(start: 4, end: 7)]
        try Data("efg".utf8).write(to: download.segmentURL(1))
        let read = try #require(try DownloadPlaybackRanges.read(for: download, at: 5, maximum: 8))
        #expect(read.url == download.segmentURL(1) && read.offset == 1 && read.length == 2)
        #expect(try DownloadPlaybackRanges.read(for: download, at: 0, maximum: 1) == nil)
    }

    @Test
    func streamWaitsForDataAndStopInterruptsWait() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        try Data("abcdefgh".utf8).write(to: download.partialURL)
        let stream = PlaybackStream(item: download)
        let first = Task.detached {
            var bytes = [UInt8](repeating: 0, count: 4)
            let count = try bytes.withUnsafeMutableBytes { raw in
                try stream.read(at: 0, into: raw.baseAddress!, maximum: raw.count)
            }
            return Data(bytes.prefix(count))
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        download.received = 3
        stream.update(download)
        #expect(try await first.value == Data("abc".utf8))
        let waiting = Task.detached {
            var bytes = [UInt8](repeating: 0, count: 1)
            return try bytes.withUnsafeMutableBytes { raw in
                try stream.read(at: 6, into: raw.baseAddress!, maximum: raw.count)
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        stream.stop()
        await #expect(throws: (any Error).self) { try await waiting.value }
    }

    @Test
    func streamRejectsRestartedDownload() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        download.received = 3
        let stream = PlaybackStream(item: download)
        download.received = 0
        stream.update(download)
        #expect(throws: (any Error).self) { try stream.check() }
    }

    @Test
    func streamAcceptsRevalidatedCloudSourceButRejectsChangedSource() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        download.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: "file",
                                                      fileSize: 8, provider: .quark)
        download.segments = [DownloadSegment(start: 0, end: 3), DownloadSegment(start: 4, end: 7)]
        download.sharedStorage = true
        let stream = PlaybackStream(item: download)
        download.checkpointValidator = "\"v1\""
        download.validator = "\"v2\""
        stream.update(download)
        try stream.check()
        download.cloudDrive = CloudDriveDownloadState(accountID: "original", fileID: "other",
                                                      fileSize: 8, provider: .quark)
        download.validator = "\"v3\""
        stream.update(download)
        #expect(throws: (any Error).self) { try stream.check() }
    }

    @Test
    func localPlaybackServesOnlyAuthorizedRanges() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var download = item(in: root)
        download.received = 8
        try Data("abcdefgh".utf8).write(to: download.partialURL)
        let stream = PlaybackStream(item: download)
        let server = try LocalPlaybackHTTP(stream: stream)
        defer { server.stop(); stream.stop() }
        let url = try await withCheckedThrowingContinuation { continuation in
            server.start { continuation.resume(with: $0) }
        }
        #expect(url.host == "127.0.0.1")
        var request = URLRequest(url: url)
        request.setValue("bytes=2-4", forHTTPHeaderField: "Range")
        let (body, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 206)
        #expect(http.value(forHTTPHeaderField: "Content-Range") == "bytes 2-4/8")
        #expect(body == Data("cde".utf8))
        request.setValue("bytes=-2", forHTTPHeaderField: "Range")
        let (tail, _) = try await URLSession.shared.data(for: request)
        #expect(tail == Data("gh".utf8))
        request.setValue("bytes=8-", forHTTPHeaderField: "Range")
        let (_, invalid) = try await URLSession.shared.data(for: request)
        #expect((invalid as? HTTPURLResponse)?.statusCode == 416)
        var unauthorized = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        unauthorized.path = "/wrong"
        let (_, denied) = try await URLSession.shared.data(from: try #require(unauthorized.url))
        #expect((denied as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test
    func localPlaybackSeparatesProbeFromPlaybackPriority() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let download = item(in: root, expected: 16 * 1024 * 1024)
        try Data().write(to: download.partialURL)
        let requests = PlaybackPriorityRequests()
        let stream = PlaybackStream(item: download, requestPriority: { requests.record($0) },
                                    requestProbe: { requests.recordProbe($0, end: $1) })
        let server = try LocalPlaybackHTTP(stream: stream)
        defer { server.stop(); stream.stop() }
        let url = try await withCheckedThrowingContinuation { continuation in
            server.start { continuation.resume(with: $0) }
        }
        var request = URLRequest(url: url)
        request.setValue("bytes=15728640-15728650", forHTTPHeaderField: "Range")
        let task = Task { try await URLSession.shared.data(for: request) }
        defer { task.cancel() }
        for _ in 0..<100 {
            if requests.firstProbe != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(requests.first == nil)
        #expect(requests.firstProbe?.0 == 15_728_640)
        #expect(requests.firstProbe?.1 == 15_728_650)
    }

    private func makeVideo(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64
        ])
        guard writer.canAdd(input) else { throw DownloadPlaybackError.invalidData }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? DownloadPlaybackError.invalidData }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? DownloadPlaybackError.invalidData }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32ARGB,
                                      nil, &buffer) == kCVReturnSuccess, let buffer,
                  adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)) else {
                throw writer.error ?? DownloadPlaybackError.invalidData
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else { throw writer.error ?? DownloadPlaybackError.invalidData }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KIKI_TEST_VLC_APP"] != nil))
    func vlcLoadsRealVideoThroughDownloadStream() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("source.mp4")
        try await makeVideo(at: video)
        let bytes = try Data(contentsOf: video)
        var download = item(in: root, expected: Int64(bytes.count))
        download.cloudDrive = CloudDriveDownloadState(accountID: "test", fileID: "video",
                                                      fileSize: download.expected, provider: .quark)
        try Data().write(to: download.partialURL)
        let bundlePath = try #require(ProcessInfo.processInfo.environment["KIKI_TEST_VLC_APP"])
        let preparation = VLCPreparation(bundle: URL(fileURLWithPath: bundlePath))
        let prepared = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try preparation.prepare() })
            }
        }
        let library = prepared.library
        let instance = prepared.instance
        let requests = PlaybackPriorityRequests()
        let stream = PlaybackStream(item: download, requestPriority: { requests.record($0) })
        let server = try LocalPlaybackHTTP(stream: stream)
        defer { server.stop() }
        let url = try await withCheckedThrowingContinuation { continuation in
            server.start { continuation.resume(with: $0) }
        }
        let media = try library.media(instance: instance, url: url)
        let player = try #require(library.newPlayer(media))
        _ = NSApplication.shared
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        library.setView(player, Unmanaged.passUnretained(view).toOpaque())
        let cleanup = VLCCleanup(library: library, player: player, media: media, instance: instance,
                                 view: view)
        var cleaning = false
        defer {
            if !cleaning {
                stream.stop()
                DispatchQueue.global(qos: .userInitiated).async { cleanup.run() }
            }
        }
        #expect(library.play(player) == 0)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(library.getTime(player) <= 0)
        #expect(requests.first == 0)
        let boundary = Int64(bytes.count) / 4
        let segments = (0..<4).map { index in
            DownloadSegment(start: Int64(index) * boundary,
                            end: index == 3 ? Int64(bytes.count) - 1 : Int64(index + 1) * boundary - 1)
        }
        try SharedParallelStorage.checkpointPrefix(item: download, segments: segments, length: 0)
        download.segments = segments
        download.sharedStorage = true
        download.parallelDisabled = false
        stream.update(download)
        let storage = try SharedParallelStorage(item: download, segments: segments)
        for (index, segment) in segments.enumerated() {
            let data = bytes.subdata(in: Int(segment.start)..<Int(segment.end + 1))
            try storage.append(data, atOffset: segment.start, segment: index)
        }
        try storage.close(flushPending: true)
        download.received = Int64(bytes.count)
        stream.update(download)
        var playbackStarted = false
        for _ in 0..<100 {
            if library.getTime(player) > 0 {
                playbackStarted = true
                break
            }
            if library.getState(player) == 7 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(playbackStarted)
        #expect(library.getLength(player) > 0)
        #expect(library.hasVideo(player) > 0)
        library.setTime(player, 2_000)
        var seeked = false
        for _ in 0..<50 {
            if library.getTime(player) >= 1_800 {
                seeked = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(seeked)
        stream.stop()
        cleaning = true
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                cleanup.run()
                continuation.resume()
            }
        }
    }
}
