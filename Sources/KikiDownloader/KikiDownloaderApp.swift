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

final class AppDelegate: NSObject, NSApplicationDelegate {
    var openMainWindow: (() -> Void)?
    var receiveBrowserLink: ((URL) -> Void)?
    var manager: DownloadManager?
    private var browserRequests: [URL] = []
    private var presentingBrowserRequest = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let manager else { return .terminateNow }
        if manager.isPreparingToQuit { return .terminateLater }
        guard manager.hasActiveTransfers else { return .terminateNow }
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
        guard !hasVisibleWindows, let openMainWindow else { return true }
        openMainWindow()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        browserRequests.append(contentsOf: urls)
        let windows = application.windows.filter { !($0 is NSPanel) && $0.canBecomeKey }
        if !windows.contains(where: { $0.isVisible || $0.isMiniaturized }) {
            openMainWindow?()
        } else if let window = windows.first(where: { $0.isMiniaturized }) {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        }
        application.activate(ignoringOtherApps: true)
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
