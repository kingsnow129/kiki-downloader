import AppKit
import Combine
import Darwin
import Foundation
import Security
import SwiftUI

typealias VLCOpen =
    @convention(c) (
        UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
        UnsafeMutablePointer<UInt64>?
    ) -> Int32
typealias VLCRead = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int) -> Int
typealias VLCSeek = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Int32
typealias VLCClose = @convention(c) (UnsafeMutableRawPointer?) -> Void

private final class VLCCursor {
    let stream: PlaybackStream
    var offset: Int64 = 0
    init(stream: PlaybackStream) { self.stream = stream }
}

private let vlcOpen: VLCOpen = { opaque, data, size in
    guard let opaque, let data, let size else { return -1 }
    let stream = Unmanaged<PlaybackStream>.fromOpaque(opaque).takeUnretainedValue()
    guard stream.size > 0 else { return -1 }
    data.pointee = Unmanaged.passRetained(VLCCursor(stream: stream)).toOpaque()
    size.pointee = UInt64(stream.size)
    return 0
}

private let vlcRead: VLCRead = { opaque, buffer, length in
    guard let opaque, let buffer, length > 0 else { return -1 }
    let cursor = Unmanaged<VLCCursor>.fromOpaque(opaque).takeUnretainedValue()
    do {
        let count = try cursor.stream.read(at: cursor.offset, into: buffer, maximum: length)
        cursor.offset += Int64(count)
        return count
    } catch {
        cursor.stream.fail(error)
        return -1
    }
}

private let vlcSeek: VLCSeek = { opaque, offset in
    guard let opaque, let target = Int64(exactly: offset) else { return -1 }
    let cursor = Unmanaged<VLCCursor>.fromOpaque(opaque).takeUnretainedValue()
    guard target <= cursor.stream.size else { return -1 }
    cursor.offset = target
    return 0
}

private let vlcClose: VLCClose = { opaque in
    guard let opaque else { return }
    Unmanaged<VLCCursor>.fromOpaque(opaque).release()
}

enum VLCPlaybackError: LocalizedError {
    case notInstalled, untrusted
    case load(String)
    case incompatible, initialization, media, player, start

    var errorDescription: String? {
        switch self {
        case .notInstalled: return "未找到 VLC。请安装官方 VLC 后重新打开播放器。"
        case .untrusted: return "无法验证已安装 VLC 的官方签名，未加载其组件。"
        case .load(let detail): return "无法加载 VLC 组件：\(detail)"
        case .incompatible: return "此 VLC 版本不兼容，请安装 VLC 3。"
        case .initialization: return "无法初始化 VLC，请检查 VLC 安装和处理器架构。"
        case .media: return "无法创建 VLC 播放来源。"
        case .player: return "无法创建 VLC 播放器。"
        case .start: return "VLC 无法开始播放此视频。"
        }
    }
}

final class VLCLibrary {
    private static let initializationLock = NSLock()
    typealias New = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?) -> OpaquePointer?
    typealias Release = @convention(c) (OpaquePointer?) -> Void
    typealias Version = @convention(c) () -> UnsafePointer<CChar>?
    typealias NewMedia =
        @convention(c) (
            OpaquePointer?, VLCOpen?, VLCRead?, VLCSeek?, VLCClose?,
            UnsafeMutableRawPointer?
        ) -> OpaquePointer?
    typealias NewPlayer = @convention(c) (OpaquePointer?) -> OpaquePointer?
    typealias SetView = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Void
    typealias Play = @convention(c) (OpaquePointer?) -> Int32
    typealias Pause = @convention(c) (OpaquePointer?, Int32) -> Void
    typealias GetState = @convention(c) (OpaquePointer?) -> Int32
    typealias HasVideo = @convention(c) (OpaquePointer?) -> UInt32
    typealias GetTime = @convention(c) (OpaquePointer?) -> Int64
    typealias SetTime = @convention(c) (OpaquePointer?, Int64) -> Void

    let new: New
    let release: Release
    let newMedia: NewMedia
    let releaseMedia: Release
    let newPlayer: NewPlayer
    let releasePlayer: Release
    let setView: SetView
    let play: Play
    let pause: Pause
    let stop: Release
    let getState: GetState
    let hasVideo: HasVideo
    let getTime: GetTime
    let getLength: GetTime
    let setTime: SetTime
    let plugins: String
    private let coreHandle: UnsafeMutableRawPointer
    private let libraryHandle: UnsafeMutableRawPointer

    static func installedBundle() throws -> URL {
        let manager = FileManager.default
        let candidates = [
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.videolan.vlc"),
            URL(fileURLWithPath: "/Applications/VLC.app"),
            manager.homeDirectoryForCurrentUser.appendingPathComponent("Applications/VLC.app"),
        ].compactMap { $0 }
        guard let url = candidates.first(where: { Bundle(url: $0)?.bundleIdentifier == "org.videolan.vlc" }) else {
            throw VLCPlaybackError.notInstalled
        }
        return url
    }

    init(bundle: URL) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule =
            "anchor apple generic and identifier \"org.videolan.vlc\" "
            + "and certificate leaf[subject.OU] = \"75GAHG3SZQ\""
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess,
            SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
            let code, let requirement,
            SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckNestedCode), requirement) == errSecSuccess
        else { throw VLCPlaybackError.untrusted }

        let directory = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        plugins = directory.appendingPathComponent("plugins", isDirectory: true).path
        let corePath = directory.appendingPathComponent("lib/libvlccore.dylib").path
        let libraryPath = directory.appendingPathComponent("lib/libvlc.dylib").path
        guard let core = dlopen(corePath, RTLD_NOW | RTLD_GLOBAL) else {
            throw VLCPlaybackError.load(dlerror().map { String(cString: $0) } ?? "系统未提供错误详情")
        }
        guard let library = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "系统未提供错误详情"
            dlclose(core)
            throw VLCPlaybackError.load(detail)
        }
        func symbol<T>(_ name: String, _: T.Type) throws -> T {
            guard let pointer = dlsym(library, name) else { throw VLCPlaybackError.incompatible }
            return unsafeBitCast(pointer, to: T.self)
        }
        do {
            let version = try symbol("libvlc_get_version", Version.self)
            guard let value = version(), String(cString: value).hasPrefix("3.") else {
                throw VLCPlaybackError.incompatible
            }
            new = try symbol("libvlc_new", New.self)
            release = try symbol("libvlc_release", Release.self)
            newMedia = try symbol("libvlc_media_new_callbacks", NewMedia.self)
            releaseMedia = try symbol("libvlc_media_release", Release.self)
            newPlayer = try symbol("libvlc_media_player_new_from_media", NewPlayer.self)
            releasePlayer = try symbol("libvlc_media_player_release", Release.self)
            setView = try symbol("libvlc_media_player_set_nsobject", SetView.self)
            play = try symbol("libvlc_media_player_play", Play.self)
            pause = try symbol("libvlc_media_player_set_pause", Pause.self)
            stop = try symbol("libvlc_media_player_stop", Release.self)
            getState = try symbol("libvlc_media_player_get_state", GetState.self)
            hasVideo = try symbol("libvlc_media_player_has_vout", HasVideo.self)
            getTime = try symbol("libvlc_media_player_get_time", GetTime.self)
            getLength = try symbol("libvlc_media_player_get_length", GetTime.self)
            setTime = try symbol("libvlc_media_player_set_time", SetTime.self)
            coreHandle = core
            libraryHandle = library
        } catch {
            dlclose(library)
            dlclose(core)
            throw error
        }
    }

    func makeInstance() throws -> OpaquePointer {
        Self.initializationLock.lock()
        defer { Self.initializationLock.unlock() }
        let old = getenv("VLC_PLUGIN_PATH").map { String(cString: $0) }
        guard setenv("VLC_PLUGIN_PATH", plugins, 1) == 0 else { throw VLCPlaybackError.initialization }
        defer {
            if let old { setenv("VLC_PLUGIN_PATH", old, 1) } else { unsetenv("VLC_PLUGIN_PATH") }
        }
        let options = ["--intf=dummy", "--no-video-title-show", "--no-snapshot-preview"]
        let allocated = options.map { strdup($0) }
        defer { for value in allocated { free(value) } }
        guard allocated.allSatisfy({ $0 != nil }) else { throw VLCPlaybackError.initialization }
        let arguments: [UnsafePointer<CChar>?] = allocated.map { $0.map { UnsafePointer<CChar>($0) } }
        guard let instance = arguments.withUnsafeBufferPointer({ new(Int32($0.count), $0.baseAddress) }) else {
            throw VLCPlaybackError.initialization
        }
        return instance
    }

    func media(instance: OpaquePointer, opaque: UnsafeMutableRawPointer) throws -> OpaquePointer {
        guard let media = newMedia(instance, vlcOpen, vlcRead, vlcSeek, vlcClose, opaque) else {
            throw VLCPlaybackError.media
        }
        return media
    }

    deinit {
        dlclose(libraryHandle)
        dlclose(coreHandle)
    }
}

final class VLCPreparation: @unchecked Sendable {
    let bundle: URL
    init(bundle: URL) { self.bundle = bundle }

    func prepare() throws -> VLCPrepared {
        let library = try VLCLibrary(bundle: bundle)
        return VLCPrepared(library: library, instance: try library.makeInstance())
    }
}

final class VLCPrepared: @unchecked Sendable {
    let library: VLCLibrary
    let instance: OpaquePointer

    init(library: VLCLibrary, instance: OpaquePointer) {
        self.library = library
        self.instance = instance
    }

    func release() { library.release(instance) }
}

final class VLCCleanup: @unchecked Sendable {
    let library: VLCLibrary
    let player: OpaquePointer?
    let media: OpaquePointer?
    let instance: OpaquePointer?
    let opaque: UnsafeMutableRawPointer?
    let view: NSView?

    init(
        library: VLCLibrary, player: OpaquePointer?, media: OpaquePointer?, instance: OpaquePointer?,
        opaque: UnsafeMutableRawPointer?, view: NSView?
    ) {
        self.library = library
        self.player = player
        self.media = media
        self.instance = instance
        self.opaque = opaque
        self.view = view
    }

    func run() {
        if let player {
            library.stop(player)
            library.releasePlayer(player)
        }
        if let media { library.releaseMedia(media) }
        if let instance { library.release(instance) }
        if let opaque { Unmanaged<PlaybackStream>.fromOpaque(opaque).release() }
        let view = self.view
        DispatchQueue.main.async { withExtendedLifetime(view) {} }
    }
}

@MainActor
private final class VLCPlaybackController: ObservableObject {
    @Published var error: String?
    @Published var buffering = true
    @Published var playing = true
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var seeking = false
    @Published var seekTime = 0.0
    private let manager: DownloadManager
    private let id: UUID
    private var library: VLCLibrary?
    private var instance: OpaquePointer?
    private var media: OpaquePointer?
    private var player: OpaquePointer?
    private var opaque: UnsafeMutableRawPointer?
    private var stream: PlaybackStream?
    private var videoView: NSView?
    private var subscription: AnyCancellable?
    private var timer: Timer?
    private var started = false
    private var closed = false

    init(manager: DownloadManager, id: UUID) {
        self.manager = manager
        self.id = id
    }

    func start(in view: NSView) {
        guard !started, !closed else { return }
        started = true
        do {
            guard let item = manager.items.first(where: { $0.id == id }), DownloadPlaybackRanges.canPlay(item) else {
                throw DownloadPlaybackError.unavailable
            }
            let stream = PlaybackStream(item: item) { [weak manager, id] offset in
                DispatchQueue.main.async { manager?.prioritizePlayback(id, offset: offset) }
            }
            self.stream = stream
            videoView = view
            subscription = manager.$items.sink { [weak stream, id] items in
                stream?.update(items.first { $0.id == id })
            }
            let preparation = VLCPreparation(bundle: try VLCLibrary.installedBundle())
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result { try preparation.prepare() }
                DispatchQueue.main.async {
                    guard let self, !self.closed else {
                        if case .success(let prepared) = result {
                            DispatchQueue.global(qos: .userInitiated).async { prepared.release() }
                        }
                        return
                    }
                    self.finishPreparing(result)
                }
            }
        } catch {
            self.error = error.localizedDescription
            stop()
        }
    }

    private func finishPreparing(_ result: Result<VLCPrepared, Error>) {
        do {
            let prepared = try result.get()
            library = prepared.library
            instance = prepared.instance
            guard let stream, let view = videoView else { throw DownloadPlaybackError.unavailable }
            try stream.check()
            let opaque = Unmanaged.passRetained(stream).toOpaque()
            self.opaque = opaque
            let media = try prepared.library.media(instance: prepared.instance, opaque: opaque)
            self.media = media
            guard let player = prepared.library.newPlayer(media) else { throw VLCPlaybackError.player }
            self.player = player
            prepared.library.setView(player, Unmanaged.passUnretained(view).toOpaque())
            guard prepared.library.play(player) == 0 else { throw VLCPlaybackError.start }
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        } catch {
            self.error = error.localizedDescription
            stop()
        }
    }

    private func refresh() {
        guard let library, let player else { return }
        let state = library.getState(player)
        buffering = state == 0 || state == 1 || state == 2 || (state == 3 && stream?.isWaiting == true)
        playing = state == 1 || state == 2 || state == 3
        time = Double(max(0, library.getTime(player))) / 1_000
        duration = Double(max(0, library.getLength(player))) / 1_000
        if state == 7 {
            error = stream?.errorMessage ?? "VLC 无法播放此文件，请检查视频格式及下载状态。"
            stop()
        } else if let message = stream?.errorMessage {
            error = message
            stop()
        }
    }

    func toggle() {
        guard let library, let player else { return }
        if playing {
            library.pause(player, 1)
            playing = false
        } else if library.play(player) == 0 {
            playing = true
        } else {
            error = VLCPlaybackError.start.localizedDescription
            stop()
        }
    }

    func seek(_ seconds: Double) {
        guard let library, let player, seconds.isFinite, seconds >= 0, seconds <= Double(Int64.max) / 1_000 else {
            return
        }
        library.setTime(player, Int64(seconds * 1_000))
    }

    func stop() {
        closed = true
        timer?.invalidate()
        timer = nil
        subscription = nil
        stream?.stop()
        guard let library else {
            stream = nil
            videoView = nil
            return
        }
        let player = self.player
        let media = self.media
        let instance = self.instance
        let opaque = self.opaque
        let view = videoView
        self.player = nil
        self.media = nil
        self.instance = nil
        self.opaque = nil
        self.library = nil
        self.stream = nil
        videoView = nil
        let cleanup = VLCCleanup(
            library: library, player: player, media: media, instance: instance,
            opaque: opaque, view: view)
        DispatchQueue.global(qos: .userInitiated).async { cleanup.run() }
    }
}

private struct VLCVideoView: NSViewRepresentable {
    @ObservedObject var controller: VLCPlaybackController

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        DispatchQueue.main.async { controller.start(in: view) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

struct DownloadPlaybackView: View {
    @ObservedObject var manager: DownloadManager
    @StateObject private var controller: VLCPlaybackController
    @Environment(\.dismiss) private var dismiss
    let id: UUID

    init(manager: DownloadManager, id: UUID) {
        self.manager = manager
        self.id = id
        _controller = StateObject(wrappedValue: VLCPlaybackController(manager: manager, id: id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(manager.items.first(where: { $0.id == id })?.name ?? "视频播放")
                    .font(.headline).lineLimit(1)
                Spacer()
                Button("关闭") { dismiss() }
            }
            VLCVideoView(controller: controller)
                .frame(minWidth: 640, minHeight: 360)
            HStack {
                Button {
                    controller.toggle()
                } label: {
                    Image(systemName: controller.playing ? "pause.fill" : "play.fill")
                }
                .disabled(controller.error != nil)
                Slider(
                    value: Binding(
                        get: {
                            controller.seeking
                                ? controller.seekTime
                                : min(controller.time, max(controller.duration, 1))
                        },
                        set: { controller.seekTime = $0 }),
                    in: 0...max(controller.duration, 1),
                    onEditingChanged: { editing in
                        controller.seeking = editing
                        if !editing { controller.seek(controller.seekTime) }
                    }
                )
                .disabled(controller.duration <= 0 || controller.error != nil)
            }
            if let error = controller.error {
                Text(error).foregroundStyle(.red)
            } else if controller.buffering {
                Text("正在缓冲；尚未下载的位置需要等待。").foregroundStyle(.secondary)
            } else {
                Text("仅播放已下载的数据；拖动到未下载位置时需要等待。").foregroundStyle(.secondary)
            }
        }
        .padding()
        .onDisappear { controller.stop() }
    }
}
