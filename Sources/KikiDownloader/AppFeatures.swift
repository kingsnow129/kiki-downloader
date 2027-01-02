import AppKit
import Sparkle
import SwiftUI

enum CloseAction: String, CaseIterable, Identifiable {
    case ask, menuBar, quit

    static let key = "closeAction"

    var id: Self { self }
    var title: String {
        switch self {
        case .ask: return "每次询问"
        case .menuBar: return "留在菜单栏"
        case .quit: return "退出"
        }
    }
}

/// Replaces closing the main window with hiding it, so downloads and parsed results stay.
final class WindowCloseProxy: NSObject, NSWindowDelegate {
    private nonisolated(unsafe) weak var original: NSWindowDelegate?
    private let shouldClose: (NSWindow) -> Bool

    init(original: NSWindowDelegate?, shouldClose: @escaping (NSWindow) -> Bool) {
        self.original = original
        self.shouldClose = shouldClose
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldClose(sender)
    }
}

struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    final class Reader: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self] in self?.onWindow?(window) }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: Reader, context: Context) {}
}

/// Finds a newly copied cloud share link. Content already on the clipboard is ignored.
struct ClipboardShareDetector {
    private var changeCount: Int?
    private var lastShare: String?

    mutating func detect(changeCount: Int, enabled: Bool,
                         text: () -> String?) -> (text: String, reference: CloudShareReference)? {
        let previous = self.changeCount
        self.changeCount = changeCount
        guard enabled, let previous, previous != changeCount,
              let value = text()?.trimmingCharacters(in: .whitespacesAndNewlines), value.count <= 20_000,
              let reference = try? CloudShareReference(input: value, passcode: "") else { return nil }
        let share = "\(reference.cloud)-\(reference.id)"
        guard share != lastShare else { return nil }
        lastShare = share
        return (value, reference)
    }
}

@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    /// Nil when the build has no update signing key, such as `swift run` and tests.
    private let controller: SPUStandardUpdaterController?

    private init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        controller = key?.isEmpty == false
            ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            : nil
    }

    var isAvailable: Bool { controller != nil }

    var checksAutomatically: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set {
            objectWillChange.send()
            controller?.updater.automaticallyChecksForUpdates = newValue
        }
    }

    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }
}

struct AboutView: View {
    @ObservedObject private var updater = AppUpdater.shared

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text("Kiki 下载器").font(.title.weight(.semibold))
            Text("版本 \(version)")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button("检查更新…") { updater.checkForUpdates() }
                .disabled(!updater.isAvailable)
            Toggle("自动检查更新", isOn: Binding(
                get: { updater.checksAutomatically },
                set: { updater.checksAutomatically = $0 }))
                .toggleStyle(.checkbox)
                .disabled(!updater.isAvailable)
            if !updater.isAvailable {
                Text("此构建未配置更新签名公钥，无法检查更新。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Link("开源地址", destination: URL(string: "https://github.com/kingsnow129/kiki-downloader")!)
            Text("MIT License · © 2026 Snow Wang")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}
