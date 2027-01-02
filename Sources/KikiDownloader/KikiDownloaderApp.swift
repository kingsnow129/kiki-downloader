import AppKit
import KikiCore
import SwiftUI

@main
struct KikiDownloaderApp: App {
    @StateObject private var manager = DownloadManager()
    @StateObject private var cloudAccounts = CloudAccounts()
    @StateObject private var shareLibrary = CloudShareLibrary()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Kiki 下载器", id: "main") {
            MainWindow(manager: manager, cloudAccounts: cloudAccounts, shareLibrary: shareLibrary,
                       appDelegate: appDelegate)
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { AppUpdater.shared.checkForUpdates() }
            }
        }
    }
}

struct MainWindow: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @ObservedObject var manager: DownloadManager
    @ObservedObject var cloudAccounts: CloudAccounts
    @ObservedObject var shareLibrary: CloudShareLibrary
    let appDelegate: AppDelegate

    var body: some View {
        ContentView(manager: manager, cloudAccounts: cloudAccounts, shareLibrary: shareLibrary,
                    appearance: $appearance)
            .frame(minWidth: 720, minHeight: 480)
            .modifier(AppAppearanceModifier(appearance: appearance))
            .background(WindowReader { appDelegate.attach($0) })
            .onAppear {
                if AliyunRenewal.shared == nil {
                    AliyunRenewal.shared = AliyunRenewal(accounts: cloudAccounts)
                    CloudWebSessions.cleanupPending(accounts: cloudAccounts, provider: .aliyun)
                }
                if XunleiRenewal.shared == nil {
                    XunleiRenewal.shared = XunleiRenewal(accounts: cloudAccounts)
                    CloudWebSessions.cleanupPending(accounts: cloudAccounts, provider: .xunlei)
                    CloudWebSessions.cleanupPending(accounts: cloudAccounts, provider: .baidu)
                }
                if PikPakRenewal.shared == nil {
                    PikPakRenewal.shared = PikPakRenewal(accounts: cloudAccounts)
                }
                if TianyiSessionStore.shared == nil {
                    TianyiSessionStore.shared = TianyiSessionStore(accounts: cloudAccounts)
                }
                manager.cloudAccountLookup = { [weak accounts = cloudAccounts] id in
                    accounts?.accounts.first { $0.id == id }
                }
                manager.selectedCloudAccount = { [weak accounts = cloudAccounts] provider in
                    accounts?.account(for: provider)
                }
                manager.restoreShareCleanups()
                appDelegate.openMainWindow = { openWindow(id: "main") }
                appDelegate.manager = manager
                appDelegate.receiveBrowserLink = { url in
                    _ = manager.add(url.absoluteString)
                }
                appDelegate.presentBrowserRequests()
            }
    }
}

struct AppAppearanceModifier: ViewModifier {
    let appearance: AppAppearance

    func body(content: Content) -> some View {
        content
            .onAppear { appearance.apply() }
            .onChange(of: appearance) { $0.apply() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var openMainWindow: (() -> Void)?
    private weak var mainWindow: NSWindow?
    private var closeProxy: WindowCloseProxy?
    private var statusItem: NSStatusItem?
    var receiveBrowserLink: ((URL) -> Void)?
    var manager: DownloadManager?
    private var browserRequests: [URL] = []
    private var presentingBrowserRequest = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "arrow.down.circle",
                                     accessibilityDescription: "Kiki 下载器")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        _ = AppUpdater.shared
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let downloading = manager?.items.filter { $0.status == .downloading } ?? []
        menu.addItem(withTitle: downloading.isEmpty ? "没有正在下载的任务" : "正在下载 \(downloading.count) 个任务",
                     action: nil, keyEquivalent: "")
        for item in downloading.prefix(5) {
            let progress = item.expected > 0 ? " \(item.received * 100 / item.expected)%" : ""
            let name = item.name.count > 32 ? item.name.prefix(31) + "…" : Substring(item.name)
            menu.addItem(withTitle: "  \(name)\(progress)", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开 Kiki 下载器", action: #selector(showMainWindow), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            .target = NSApp
    }

    @objc private func checkForUpdates() {
        AppUpdater.shared.checkForUpdates()
    }

    func attach(_ window: NSWindow) {
        guard window.delegate !== closeProxy || closeProxy == nil else { return }
        mainWindow = window
        closeProxy = WindowCloseProxy(original: window.delegate) { [weak self] window in
            self?.handleClose(window)
            return false
        }
        window.delegate = closeProxy
    }

    @objc func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        if let mainWindow {
            if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func handleClose(_ window: NSWindow) {
        var action = UserDefaults.standard.string(forKey: CloseAction.key).flatMap(CloseAction.init) ?? .ask
        if action == .ask {
            let alert = NSAlert()
            alert.messageText = "关闭窗口"
            alert.informativeText = "留在菜单栏后下载会继续，可从屏幕顶部的图标重新打开或退出。"
            alert.addButton(withTitle: "留在菜单栏")
            alert.addButton(withTitle: "退出")
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "不再提示（可在设置中修改）"
            switch alert.runModal() {
            case .alertFirstButtonReturn: action = .menuBar
            case .alertSecondButtonReturn: action = .quit
            default: return
            }
            if alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(action.rawValue, forKey: CloseAction.key)
            }
        }
        if action == .quit {
            NSApp.terminate(nil)
        } else if window.styleMask.contains(.fullScreen) {
            var observer: NSObjectProtocol?
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main
            ) { [weak self] _ in
                observer.map(NotificationCenter.default.removeObserver)
                self?.hide(window)
            }
            window.toggleFullScreen(nil)
        } else {
            hide(window)
        }
    }

    private func hide(_ window: NSWindow) {
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let manager else { return .terminateNow }
        if manager.isPreparingToQuit { return .terminateLater }
        guard manager.hasActiveTransfers else { return .terminateNow }
        sender.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "还有下载任务正在进行"
        alert.informativeText = "退出前会暂停下载并保存进度，下次打开后可以手动继续。"
        alert.addButton(withTitle: "暂停并退出")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        DispatchQueue.main.async {
            manager.pauseForTermination { error in
                if let error {
                    let alert = NSAlert()
                    alert.messageText = "无法安全退出"
                    alert.informativeText = error
                    alert.alertStyle = .warning
                    alert.runModal()
                }
                sender.reply(toApplicationShouldTerminate: error == nil)
            }
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows, mainWindow != nil || openMainWindow != nil else { return true }
        showMainWindow()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        browserRequests.append(contentsOf: urls)
        showMainWindow()
        presentBrowserRequests()
    }

    func presentBrowserRequests() {
        guard receiveBrowserLink != nil, !presentingBrowserRequest, !browserRequests.isEmpty else { return }
        presentingBrowserRequest = true
        DispatchQueue.main.async {
            while !self.browserRequests.isEmpty {
                let request = self.browserRequests.removeFirst()
                let alert = NSAlert()
                do {
                    let url = try BrowserLink.parse(request)
                    alert.messageText = "下载浏览器发送的链接？"
                    alert.informativeText = url.absoluteString
                    alert.addButton(withTitle: "下载")
                    alert.addButton(withTitle: "取消")
                    if alert.runModal() == .alertFirstButtonReturn {
                        self.receiveBrowserLink?(url)
                    }
                } catch {
                    alert.messageText = "无法处理浏览器链接"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
            self.presentingBrowserRequest = false
        }
    }
}
