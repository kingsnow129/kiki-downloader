import AppKit
import SwiftUI

private enum SidebarSection: Hashable {
    case downloads, tasks, accounts, diagnostics, settings
}

private enum DownloadTab: Hashable {
    case direct, share, drive
}

private struct AppToast: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

private struct AppDialog: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    let cancelTitle: String
    let destructive: Bool
    let onConfirm: () -> Void
}

private struct AppTip {
    let icon: String
    let title: String
    let message: String
}

@MainActor
private final class AppTipCarouselState: ObservableObject {
    @Published var index = 0
}

private struct AppTipCarousel: View {
    private let tips = [
        AppTip(icon: "link", title: "小贴士", message: "粘贴分享链接后可直接解析并切换目录。"),
        AppTip(icon: "pause.circle", title: "小贴士", message: "任务暂停后继续可保留已下载进度。"),
        AppTip(icon: "line.3.horizontal", title: "小贴士", message: "按住 ⌘ 或 Shift 可批量管理任务。"),
        AppTip(icon: "play.rectangle", title: "小贴士", message: "支持在下载任务中打开播放器边下边播。"),
        AppTip(icon: "lock.shield", title: "小贴士", message: "网盘凭证保存在本机钥匙串，不会上传。")
    ]

    @StateObject private var state = AppTipCarouselState()

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(tips[state.index].title, systemImage: tips[state.index].icon)
                    .font(.caption.weight(.medium))
                Spacer()
                HStack(spacing: 2) {
                    Button {
                        state.index = (state.index - 1 + tips.count) % tips.count
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    Button {
                        state.index = (state.index + 1) % tips.count
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            Text(tips[state.index].message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .topLeading)
                .lineLimit(2)
                .truncationMode(.tail)
            HStack(spacing: 4) {
                ForEach(tips.indices, id: \.self) { position in
                    Circle()
                        .fill(position == state.index ? Color.accentColor : Color.secondary.opacity(0.35))
                        .frame(width: position == state.index ? 5 : 4, height: position == state.index ? 5 : 4)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(height: 96)
        .task(id: state.index) {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            state.index = (state.index + 1) % tips.count
        }
    }
}

@MainActor
private final class ShareLinkClearButtonState: ObservableObject {
    @Published var hovering = false
}

private struct ShareLinkClearButton: View {
    let action: () -> Void
    @StateObject private var state = ShareLinkClearButtonState()

    var body: some View {
        ZStack {
            Circle()
                .fill(state.hovering ? Color.secondary.opacity(0.16) : Color.clear)
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
        }
        .frame(width: 22, height: 22)
        .contentShape(Circle())
        .highPriorityGesture(TapGesture().onEnded(action))
        .onHover { hovering in
            state.hovering = hovering
        }
    }
}

private struct AppDialogView: View {
    let dialog: AppDialog
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(dialog.title, systemImage: dialog.destructive ? "exclamationmark.triangle" : "questionmark.circle")
                .font(.headline)
            Text(dialog.message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(dialog.cancelTitle) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(dialog.confirmTitle) {
                    dismiss()
                    dialog.onConfirm()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(dialog.destructive ? .red : .accentColor)
            }
        }
        .padding(20)
        .frame(width: 430)
    }
}

private enum ShareLibraryPanel: String, Identifiable {
    case favorites, history
    var id: String { rawValue }
    var title: String { self == .favorites ? "收藏夹" : "解析历史" }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    func apply() {
        switch self {
        case .system:
            NSApp.appearance = nil
        case .light, .dark:
            let name: NSAppearance.Name = self == .light ? .aqua : .darkAqua
            guard let appearance = NSAppearance(named: name) else {
                NSLog("无法设置界面外观：系统外观 %@ 不可用", name.rawValue)
                return
            }
            NSApp.appearance = appearance
        }
    }
}

@MainActor
private final class SidebarState: ObservableObject {
    @Published var selection: SidebarSection? = .downloads
    @Published var downloadTab: DownloadTab = .direct
    @Published var dialog: AppDialog?
    @Published var toast: AppToast?

    func showToast(_ message: String) {
        toast = AppToast(message: message)
    }
}

@MainActor
private final class CloudShareViewState: ObservableObject {
    @Published var shareInput = ""
    @Published var sharePasscode = ""
    @Published var shareReference: CloudShareReference?
    @Published var shareToken: String?
    @Published var shareAccountID: String?
    @Published var sharePath: [CloudShareDirectory] = []
    @Published var shareEntries: [CloudFileEntry] = []
    @Published var selectedEntries: Set<String> = []
    @Published var filter = ""
    @Published var scrollTarget: String?
    @Published var shareError: String?
    @Published var shareNotice: String?
    @Published var shareLoading = false
    @Published var libraryPanel: ShareLibraryPanel?
    @Published var libraryError: String?
    var shareClient: (any CloudShareService)?
    var shareRequest: Task<Void, Never>?
    var shareRequestID = UUID()

    var filteredEntries: [CloudFileEntry] {
        filterShareEntries(shareEntries, query: filter)
    }
}

@MainActor
private final class CloudDriveViewState: ObservableObject {
    @Published var accountID: String?
    @Published var path: [CloudShareDirectory] = []
    @Published var entries: [CloudFileEntry] = []
    @Published var selection: Set<String> = []
    @Published var filter = ""
    @Published var error: String?
    @Published var loading = false
    var request: Task<Void, Never>?
    var requestID = UUID()

    var filteredEntries: [CloudFileEntry] { filterShareEntries(entries, query: filter) }
}

struct ContentView: View {
    @ObservedObject var manager: DownloadManager
    @ObservedObject var cloudAccounts: CloudAccounts
    @ObservedObject var shareLibrary: CloudShareLibrary
    @Binding var appearance: AppAppearance
    @StateObject private var sidebar = SidebarState()
    @StateObject private var share = CloudShareViewState()
    @StateObject private var drive = CloudDriveViewState()

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $sidebar.selection) {
                    Section("Kiki 下载器") {
                        Label("下载", systemImage: "arrow.down.circle")
                            .tag(SidebarSection.downloads)
                        HStack {
                            Label("任务", systemImage: "list.bullet.rectangle")
                            Spacer()
                            if !manager.items.isEmpty {
                                Text("\(manager.items.count)").foregroundStyle(.secondary)
                            }
                        }
                        .tag(SidebarSection.tasks)
                        Label("账号", systemImage: "person.crop.circle")
                            .tag(SidebarSection.accounts)
                        Label("日志", systemImage: "doc.text.magnifyingglass")
                            .tag(SidebarSection.diagnostics)
                        Label("设置", systemImage: "gearshape")
                            .tag(SidebarSection.settings)
                    }
                }
                .listStyle(.sidebar)
                Divider()
                AppTipCarousel()
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 190, max: 240)
        } detail: {
            VStack(spacing: 0) {
                if let error = manager.storageError {
                    errorBanner(error)
                }
                if let error = manager.directoryError {
                    errorBanner(error)
                }
                if let error = cloudAccounts.error, sidebar.selection != .accounts {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .textSelection(.enabled)
                        Spacer()
                        Button("查看账号") { sidebar.selection = .accounts }
                    }
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08))
                }
                if manager.isPreparingToQuit {
                    Label("正在暂停下载并保存进度…", systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                switch sidebar.selection {
                case .accounts:
                    accountsPage
                case .diagnostics:
                    ResponseDiagnosticsView()
                case .settings:
                    settingsPage
                case .tasks:
                    DownloadTasksView(manager: manager)
                case .downloads, .none:
                    downloadsPage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SidebarMaterial())
            .navigationTitle(pageTitle)
            .toolbarBackground(.hidden, for: .windowToolbar)
            .overlay(alignment: .top) {
                if let toast = sidebar.toast {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(toast.message)
                            .lineLimit(2)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Button {
                            sidebar.toast = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: 520)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.5))
                    }
                    .padding(.top, 10)
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .task(id: sidebar.toast?.id) {
                guard sidebar.toast != nil else { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    sidebar.toast = nil
                }
            }
        }
        .disabled(manager.isPreparingToQuit)
        .onChange(of: cloudAccounts.revision) { _ in
            cancelShareRequest()
            if share.shareAccountID != nil || share.shareReference == nil {
                share.shareReference = nil
                share.shareToken = nil
                share.shareAccountID = nil
                share.shareClient = nil
                share.sharePath = []
                share.shareEntries = []
                share.selectedEntries = []
                share.filter = ""
                share.scrollTarget = nil
            }
            share.shareError = nil
            share.shareNotice = nil
            cancelDriveRequest()
            drive.accountID = nil
            drive.path = []
            drive.entries = []
            drive.selection = []
            drive.filter = ""
            drive.error = nil
            if sidebar.downloadTab == .drive {
                loadDriveDirectory([CloudShareDirectory(id: "0", name: "我的网盘")])
            }
        }
        .onChange(of: sidebar.downloadTab) { tab in
            if tab == .drive, drive.accountID == nil {
                loadDriveDirectory([CloudShareDirectory(id: "0", name: "我的网盘")])
            }
        }
        .sheet(isPresented: $cloudAccounts.showingLogin, onDismiss: {
            if case .baiduPage = cloudAccounts.loginMethod { cloudAccounts.loginMethod = .qr }
        }) {
            switch cloudAccounts.loginMethod {
            case .qr:
                QuarkLoginView(accounts: cloudAccounts)
            case .web(let provider):
                CloudWebLoginView(accounts: cloudAccounts, provider: provider)
            case .baiduPage(let url, let session):
                CloudWebLoginView(accounts: cloudAccounts, provider: .baidu, page: url, webSessionID: session)
            }
        }
        .sheet(item: $share.libraryPanel) { panel in
            shareLibrarySheet(panel)
        }
        .sheet(item: $sidebar.dialog) { dialog in
            AppDialogView(dialog: dialog) {
                sidebar.dialog = nil
            }
        }
    }

    private var downloadsPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(title: "下载", subtitle: "粘贴分享链接解析，或先登录后在「我的网盘」里选择文件")

            HStack(spacing: 18) {
                downloadTabButton("普通下载", tab: .direct)
                downloadTabButton("分享链接", tab: .share)
                downloadTabButton("我的网盘", tab: .drive)
            }
            .frame(height: 34)

            switch sidebar.downloadTab {
            case .direct:
                ScrollView {
                    directDownloadCard
                }
                .scrollContentBackground(.hidden)
            case .share:
                VStack(spacing: 16) {
                    shareCard
                    shareBrowser
                }
            case .drive:
                driveBrowser
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func downloadTabButton(_ title: String, tab: DownloadTab) -> some View {
        Button {
            sidebar.downloadTab = tab
        } label: {
            Text(title)
                .font(.callout.weight(sidebar.downloadTab == tab ? .semibold : .regular))
                .foregroundStyle(sidebar.downloadTab == tab ? Color.primary : Color.secondary)
                .padding(.horizontal, 2)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) {
                    if sidebar.downloadTab == tab {
                        Rectangle()
                            .fill(Color.primary)
                            .frame(height: 2)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private var directDownloadCard: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 14) {
                Label("新建下载", systemImage: "plus.circle")
                    .font(.headline)
                HStack(spacing: 10) {
                    TextField("粘贴 HTTP 或 HTTPS 文件直链", text: $manager.input)
                        .downloadField()
                        .onSubmit(addDownload)
                    Button(action: addDownload) {
                        Label("开始下载", systemImage: "arrow.down")
                    }
                    .buttonStyle(DownloadPrimaryButtonStyle(height: 42))
                    .keyboardShortcut(.return, modifiers: .command)
                }
                if let error = manager.inputError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Divider()
                downloadDirectoryRow
            }
        }
    }

    private var downloadDirectoryRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text("保存到")
                .foregroundStyle(.secondary)
            Text(manager.directory.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button("更改…") { manager.chooseDirectory() }
                .buttonStyle(DownloadSecondaryButtonStyle(height: 24))
        }
        .font(.caption)
    }

    private var shareCard: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    TextField("粘贴分享链接", text: $share.shareInput)
                        .downloadField(trailingInset: !share.shareInput.isEmpty ? 20 : 0)
                        .overlay(alignment: .trailing) {
                            if !share.shareInput.isEmpty {
                                ShareLinkClearButton {
                                    cancelShareRequest()
                                    share.shareInput = ""
                                    share.sharePasscode = ""
                                    share.shareReference = nil
                                    share.shareToken = nil
                                    share.shareAccountID = nil
                                    share.shareClient = nil
                                    share.sharePath = []
                                    share.shareEntries = []
                                    share.selectedEntries = []
                                    share.filter = ""
                                    share.shareError = nil
                                    share.shareNotice = nil
                                }
                                .padding(.trailing, 6)
                                .help("清空分享链接")
                            }
                        }
                    TextField("提取码", text: $share.sharePasscode)
                        .downloadField(width: 130)
                    Button("解析") { parseShare() }
                        .disabled(share.shareLoading)
                        .buttonStyle(DownloadPrimaryButtonStyle(height: 42, minWidth: 76))
                }
                if let error = share.shareError {
                    HStack {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        if let reference = share.shareReference,
                           cloudAccounts.account(for: reference.cloud) == nil {
                            Button("前往账号登录") { sidebar.selection = .accounts }
                        }
                    }
                }
                if let notice = share.shareNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                }
                if let error = shareLibrary.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                Divider()
                downloadDirectoryRow
            }
        }
    }

    private var shareBrowser: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Label("分享文件", systemImage: "folder")
                        .font(.headline)
                    Spacer(minLength: 8)
                    if share.shareLoading, share.shareReference != nil {
                        Text("正在处理…").font(.caption).foregroundStyle(.secondary)
                        ProgressView().controlSize(.small)
                    }
                }
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(share.sharePath.enumerated()), id: \.offset) { index, component in
                                if index > 0 { Text("/").foregroundStyle(.secondary) }
                                if index == share.sharePath.count - 1 {
                                    Text(component.name).foregroundStyle(.secondary)
                                } else {
                                    Button(component.name) {
                                        loadShareDirectory(Array(share.sharePath.prefix(index + 1)))
                                    }
                                    .buttonStyle(.link)
                                    .disabled(share.shareLoading)
                                }
                            }
                        }
                        .font(.caption)
                    }
                    TextField("搜索当前目录", text: $share.filter)
                        .downloadField(width: 150, height: 32)
                        .disabled(share.shareReference == nil || share.shareLoading)
                    Button("收藏") { share.libraryError = nil; share.libraryPanel = .favorites }
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button("解析历史") { share.libraryError = nil; share.libraryPanel = .history }
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button("上级") { loadShareDirectory(Array(share.sharePath.dropLast())) }
                        .disabled(share.sharePath.count <= 1 || share.shareLoading)
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button("刷新") { loadShareDirectory(share.sharePath, resetFilter: false) }
                        .disabled(share.shareReference == nil || share.shareLoading)
                        .buttonStyle(DownloadSecondaryButtonStyle())
                }
                if share.shareReference != nil {
                    shareSelectAllButton
                }
                Divider()
                if share.shareLoading && share.shareReference == nil {
                    ProgressView("正在读取分享…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if share.shareReference == nil {
                    Text("解析分享链接后，文件会显示在这里。")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if share.filteredEntries.isEmpty {
                    Text(share.shareLoading ? "正在读取目录…" :
                         (share.shareEntries.isEmpty ? "此目录为空。" : "没有匹配的文件或文件夹。"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ShareFileTable(entries: share.filteredEntries, selection: $share.selectedEntries,
                                   directoryID: share.sharePath.last?.id, scrollTarget: share.scrollTarget,
                                   isLoading: share.shareLoading, open: openShareDirectory,
                                   download: share.shareReference?.cloud == .baidu ? nil : { downloadShares($0) },
                                   favorite: favoriteSelectedEntry)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if share.shareReference != nil {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("点击勾选，Shift 点击连选；双击文件夹打开。")
                            if share.shareReference?.cloud == .baidu {
                                Text("百度分享支持浏览和收藏，暂不支持下载。")
                            } else {
                                Text(share.shareReference?.cloud == .aliyun || share.shareReference?.cloud == .xunlei
                                     || share.shareReference?.cloud == .pikpak || share.shareReference?.cloud == .tianyi
                                     ? "分享文件通过转存下载，下载成功后清理副本。"
                                     : "优先免转存下载；失败后自动转存，下载成功后清理副本。")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Spacer()
                        if share.shareReference?.cloud != .baidu {
                            Button("下载选中") { downloadShares(share.selectedEntries) }
                                .disabled(share.selectedEntries.isEmpty || share.shareLoading)
                                .buttonStyle(DownloadPrimaryButtonStyle())
                            Button("下载全部") { downloadShares(nil) }
                                .disabled(share.shareEntries.isEmpty || share.shareLoading)
                                .buttonStyle(DownloadSecondaryButtonStyle())
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: share.filter) { _ in
            share.selectedEntries.formIntersection(Set(share.filteredEntries.map(\.id)))
            share.scrollTarget = nil
        }
    }

    private var driveBrowser: some View {
        let readOnly = cloudAccounts.accounts.first(where: { $0.id == drive.accountID })?.cloud == .baidu
        return SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("我的网盘", systemImage: "externaldrive")
                        .font(.headline)
                    if let account = cloudAccounts.accounts.first(where: { $0.id == drive.accountID }) {
                        Text("\(account.cloud.title) · \(account.name)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if drive.loading {
                        Text("正在读取…").font(.caption).foregroundStyle(.secondary)
                        ProgressView().controlSize(.small)
                    }
                    Button("账号") { sidebar.selection = .accounts }
                        .buttonStyle(DownloadSecondaryButtonStyle(height: 26))
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(CloudProvider.allCases, id: \.self) { provider in
                            let selectedAccount = cloudAccounts.account(for: provider)
                            let selected = cloudAccounts.accounts.first(where: { $0.id == drive.accountID })?.cloud == provider
                            Button {
                                if let account = selectedAccount {
                                    selectAccount(account.id)
                                    loadDriveDirectory([CloudShareDirectory(id: "0", name: "我的网盘")])
                                } else {
                                    sidebar.selection = .accounts
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    providerIcon(provider)
                                    Text(provider.title)
                                }
                                .foregroundStyle(selected ? Color.primary : Color.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                                .background(selected ? Color.accentColor.opacity(0.10) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .overlay(alignment: .bottom) {
                                    if selected {
                                        Rectangle().fill(Color.primary).frame(height: 2)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let error = drive.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(drive.path.enumerated()), id: \.offset) { index, component in
                                if index > 0 { Text("/").foregroundStyle(.secondary) }
                                if index == drive.path.count - 1 {
                                    Text(component.name).foregroundStyle(.secondary)
                                } else {
                                    Button(component.name) {
                                        loadDriveDirectory(Array(drive.path.prefix(index + 1)))
                                    }
                                    .buttonStyle(.link)
                                    .disabled(drive.loading)
                                }
                            }
                        }
                        .font(.caption)
                    }
                    TextField("搜索当前目录", text: $drive.filter)
                        .downloadField(width: 150, height: 32)
                        .disabled(drive.accountID == nil || drive.loading)
                    Button("上级") { loadDriveDirectory(Array(drive.path.dropLast())) }
                        .disabled(drive.path.count <= 1 || drive.loading)
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button("刷新") {
                        loadDriveDirectory(drive.path.isEmpty
                            ? [CloudShareDirectory(id: "0", name: "我的网盘")] : drive.path, resetFilter: false)
                    }
                    .disabled(drive.loading)
                    .buttonStyle(DownloadSecondaryButtonStyle())
                }
                if drive.accountID != nil {
                    let visible = Set(drive.filteredEntries.map(\.id))
                    let selected = visible.intersection(drive.selection)
                    let state: NSControl.StateValue = visible.isEmpty || selected.isEmpty
                        ? .off : selected == visible ? .on : .mixed
                    ShareSelectAllCheckbox(state: state, isEnabled: !visible.isEmpty && !drive.loading) {
                        drive.selection = toggleVisibleShareSelection(drive.selection, visible: visible)
                    }
                    .fixedSize()
                }
                Divider()
                if drive.accountID == nil || drive.filteredEntries.isEmpty {
                    Text(drive.loading ? "正在读取网盘…" : drive.accountID == nil ? "请确认已登录网盘账号并点击刷新。"
                         : drive.entries.isEmpty ? "此目录为空。" : "没有匹配的文件或文件夹。")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ShareFileTable(entries: drive.filteredEntries, selection: $drive.selection,
                                   directoryID: drive.path.last?.id, scrollTarget: nil, isLoading: drive.loading,
                                   open: { entry in
                                       loadDriveDirectory(drive.path + [CloudShareDirectory(id: entry.id, name: entry.name)])
                                   }, download: readOnly ? nil : { downloadDriveFiles($0) }, favorite: nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if drive.accountID != nil {
                    HStack {
                        Text("点击勾选，Shift 点击连选；双击文件夹打开。不会修改网盘文件。")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if readOnly {
                            Text("百度网盘暂仅支持浏览").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button("下载选中") { downloadDriveFiles(drive.selection) }
                                .disabled(drive.selection.isEmpty || drive.loading)
                                .buttonStyle(DownloadPrimaryButtonStyle())
                            Button("下载全部") { downloadDriveFiles(nil) }
                                .disabled(drive.entries.isEmpty || drive.loading)
                                .buttonStyle(DownloadSecondaryButtonStyle())
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: drive.filter) { _ in
            drive.selection.formIntersection(Set(drive.filteredEntries.map(\.id)))
        }
    }

    private func cancelDriveRequest() {
        drive.requestID = UUID()
        drive.request?.cancel()
        drive.request = nil
        drive.loading = false
    }

    private func loadDriveDirectory(_ path: [CloudShareDirectory], resetFilter: Bool = true) {
        guard let directory = path.last,
              let account = cloudAccounts.accounts.first(where: { $0.id == cloudAccounts.selectedID }) else {
            drive.error = "请先登录网盘账号。"
            return
        }
        do {
            let client = try CloudProviders.driveListing(account: account)
            cancelDriveRequest()
            let requestID = drive.requestID
            let revision = cloudAccounts.revision
            drive.loading = true
            drive.error = nil
            drive.request = Task { @MainActor in
                do {
                    let entries = try await client.listDrive(directory: directory.id)
                    guard !Task.isCancelled, drive.requestID == requestID, cloudAccounts.revision == revision else { return }
                    drive.accountID = account.id
                    drive.path = path
                    drive.entries = entries
                    drive.selection = []
                    if resetFilter { drive.filter = "" }
                    drive.loading = false
                } catch {
                    guard !Task.isCancelled, drive.requestID == requestID, cloudAccounts.revision == revision else { return }
                    drive.error = "读取网盘失败：\(error.localizedDescription)"
                    drive.loading = false
                }
            }
        } catch {
            drive.error = "读取网盘失败：\(error.localizedDescription)"
        }
    }

    private func downloadDriveFiles(_ selection: Set<String>?) {
        guard !drive.loading, let directory = drive.path.last,
              let account = cloudAccounts.accounts.first(where: {
                  $0.id == cloudAccounts.selectedID && $0.id == drive.accountID
              }) else {
            drive.error = "账号不可用，请重新读取网盘。"
            return
        }
        let entries = shareEntriesForDownload(drive.entries, selection: selection)
        guard !entries.isEmpty else { return }
        do {
            let client = try CloudProviders.service(account: account)
            cancelDriveRequest()
            let requestID = drive.requestID
            let revision = cloudAccounts.revision
            drive.loading = true
            drive.error = nil
            drive.request = Task { @MainActor in
                do {
                    let files = try await collectShareFiles(entries, directoryID: directory.id) {
                        try await client.listDrive(directory: $0)
                    }
                    guard !Task.isCancelled, drive.requestID == requestID, cloudAccounts.revision == revision else { return }
                    drive.loading = false
                    guard !files.isEmpty else {
                        drive.error = "选中的文件夹中没有可下载的文件。"
                        return
                    }
                    if manager.addDriveFiles(files, accountID: account.id, provider: account.cloud) {
                        sidebar.selection = .tasks
                    } else {
                        drive.error = manager.inputError
                    }
                } catch {
                    guard !Task.isCancelled, drive.requestID == requestID, cloudAccounts.revision == revision else { return }
                    drive.loading = false
                    drive.error = "无法准备下载：\(error.localizedDescription)"
                }
            }
        } catch {
            drive.error = "无法准备下载：\(error.localizedDescription)"
        }
    }

    private var shareSelectAllButton: some View {
        let visible = Set(share.filteredEntries.map(\.id))
        let selected = visible.intersection(share.selectedEntries)
        let allSelected = !visible.isEmpty && selected == visible
        let state: NSControl.StateValue = allSelected ? .on : (selected.isEmpty ? .off : .mixed)
        return ShareSelectAllCheckbox(state: state, isEnabled: !visible.isEmpty && !share.shareLoading) {
            share.selectedEntries = toggleVisibleShareSelection(share.selectedEntries, visible: visible)
        }
        .fixedSize()
    }

    private func openShareDirectory(_ entry: CloudFileEntry) {
        guard !share.shareLoading else { return }
        share.shareNotice = nil
        loadShareDirectory(share.sharePath + [CloudShareDirectory(id: entry.id, name: entry.name)])
    }

    private func favoriteShareLink() {
        do {
            let reference = try CloudShareReference(input: share.shareInput, passcode: share.sharePasscode)
            let name = share.shareReference?.id == reference.id && share.shareReference?.cloud == reference.cloud
                ? (share.shareEntries.first(where: \.isDirectory)?.name ?? "\(reference.cloud.title)分享 \(reference.id)")
                : "\(reference.cloud.title)分享 \(reference.id)"
            try shareLibrary.favorite(reference, name: name, path: [.root], target: nil)
            share.shareError = nil
            share.shareNotice = "已收藏分享链接。"
            sidebar.showToast("分享链接已收藏")
        } catch {
            share.shareNotice = nil
            share.shareError = "无法收藏链接：\(error.localizedDescription)"
        }
    }

    private func favoriteSelectedEntry(_ selection: Set<String>) {
        guard selection.count == 1, let id = selection.first,
              let entry = share.shareEntries.first(where: { $0.id == id }),
              let reference = share.shareReference, !share.sharePath.isEmpty else {
            share.shareError = "请选择一个文件或文件夹后收藏。"
            return
        }
        do {
            let target = CloudFavoriteTarget(id: entry.id, name: entry.name, isDirectory: entry.isDirectory)
            try shareLibrary.favorite(reference, name: entry.name, path: share.sharePath, target: target)
            share.shareError = nil
            share.shareNotice = "已收藏：\(entry.name)"
        } catch {
            share.shareNotice = nil
            share.shareError = "无法收藏文件：\(error.localizedDescription)"
        }
    }

    private func shareLibrarySheet(_ panel: ShareLibraryPanel) -> some View {
        let records = panel == .favorites ? shareLibrary.favorites : shareLibrary.history
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(panel.title).font(.headline)
                Spacer()
                Button("关闭") { share.libraryPanel = nil }
            }
            if let error = shareLibrary.error ?? share.libraryError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if records.isEmpty {
                Text(panel == .favorites ? "还没有收藏。可收藏分享链接或右键收藏文件。" : "还没有解析历史。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(records) { record in
                        HStack {
                            Button {
                                share.libraryPanel = nil
                                share.shareInput = record.reference.url
                                share.sharePasscode = record.reference.passcode
                                parseShare(saved: record.target == nil ? nil : record)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(record.name).lineLimit(1)
                                    Text("\(record.target == nil ? "分享" : "文件") · \(record.reference.id)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Button("删除") {
                                do {
                                    if panel == .favorites {
                                        try shareLibrary.removeFavorite(record.id)
                                    } else {
                                        try shareLibrary.removeHistory(record.id)
                                    }
                                    share.libraryError = nil
                                } catch {
                                    share.libraryError = "删除失败：\(error.localizedDescription)"
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
            HStack {
                Spacer()
                Button("清空\(panel.title)") {
                    sidebar.dialog = AppDialog(
                        title: "清空\(panel.title)",
                        message: "确定清空\(panel.title)中的全部记录？此操作不会删除已下载的文件。",
                        confirmTitle: "清空",
                        cancelTitle: "取消",
                        destructive: true
                    ) {
                        do {
                            if panel == .favorites { try shareLibrary.clearFavorites() }
                            else { try shareLibrary.clearHistory() }
                            share.libraryError = nil
                            sidebar.showToast("\(panel.title)已清空")
                        } catch {
                            share.libraryError = "清空失败：\(error.localizedDescription)"
                        }
                    }
                }
                    .disabled(records.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }

    private func downloadShares(_ selection: Set<String>?) {
        guard !share.shareLoading, let reference = share.shareReference, let token = share.shareToken,
              let directory = share.sharePath.last, let client = share.shareClient else {
            share.shareError = "分享不可用，请重新解析。"
            return
        }
        let account: CloudAccount?
        if let accountID = share.shareAccountID {
            account = cloudAccounts.accounts.first { $0.id == accountID && $0.cloud == reference.cloud }
        } else {
            account = cloudAccounts.account(for: reference.cloud)
        }
        guard let account else {
            share.shareError = cloudAccounts.error ?? "下载前请先在“账号”中登录\(reference.cloud.title)账号。"
            return
        }
        let entries = shareEntriesForDownload(share.shareEntries, selection: selection)
        guard !entries.isEmpty else { return }
        cancelShareRequest()
        let requestID = share.shareRequestID
        let accountRevision = cloudAccounts.revision
        share.shareLoading = true
        share.shareError = nil
        share.shareRequest = Task { @MainActor in
            do {
                let files = try await collectShareFiles(entries, directoryID: directory.id) { id in
                    try await client.list(share: reference, token: token, directory: id)
                }
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                share.shareLoading = false
                guard !files.isEmpty else {
                    share.shareError = "选中的文件夹中没有可下载的文件。"
                    return
                }
                if manager.addShares(reference, files: files, accountID: account.id) {
                    sidebar.selection = .tasks
                } else {
                    share.shareError = manager.inputError
                }
            } catch {
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                share.shareLoading = false
                share.shareError = "无法准备下载：\(error.localizedDescription)"
            }
        }
    }

    private func cancelShareRequest() {
        share.shareRequestID = UUID()
        share.shareRequest?.cancel()
        share.shareRequest = nil
        share.shareLoading = false
    }

    private func parseShare(saved: CloudSavedShare? = nil) {
        cancelShareRequest()
        share.shareReference = nil
        share.shareToken = nil
        share.shareAccountID = nil
        share.shareClient = nil
        share.sharePath = []
        share.shareEntries = []
        share.selectedEntries = []
        share.filter = ""
        share.scrollTarget = nil
        share.shareError = nil
        share.shareNotice = nil
        do {
            let reference = try CloudShareReference(input: share.shareInput, passcode: share.sharePasscode)
            let account = cloudAccounts.account(for: reference.cloud)
            let client = try CloudProviders.shareService(provider: reference.cloud, account: account)
            let requestID = share.shareRequestID
            let accountRevision = cloudAccounts.revision
            share.shareLoading = true
            share.shareRequest = Task { @MainActor in
                do {
                    let token = try await client.token(for: reference)
                    let entries = try await client.list(share: reference, token: token, directory: "0")
                    guard !Task.isCancelled, share.shareRequestID == requestID,
                          cloudAccounts.revision == accountRevision else { return }
                    share.shareReference = reference
                    share.shareToken = token
                    share.shareAccountID = account?.id
                    share.shareClient = client
                    share.sharePath = [.root]
                    share.shareEntries = entries
                    sidebar.showToast("\(reference.cloud.title)分享解析成功")
                    do {
                        let name = entries.first(where: \.isDirectory)?.name ?? "（根目录）· \(entries.count) 个文件"
                        try shareLibrary.record(reference, name: name)
                    } catch {
                        share.shareError = "解析成功，但无法保存解析历史：\(error.localizedDescription)"
                    }
                    if let saved, saved.target != nil {
                        do {
                            let location = try await locateShareFavorite(saved, rootEntries: entries) { id in
                                try await client.list(share: reference, token: token, directory: id)
                            }
                            guard !Task.isCancelled, share.shareRequestID == requestID,
                                  cloudAccounts.revision == accountRevision else { return }
                            share.sharePath = location.path
                            share.shareEntries = location.entries
                            share.selectedEntries = [location.selectedID]
                            share.scrollTarget = location.selectedID
                        } catch {
                            guard !Task.isCancelled, share.shareRequestID == requestID,
                                  cloudAccounts.revision == accountRevision else { return }
                            let message = "无法定位收藏：\(error.localizedDescription)"
                            share.shareError = [share.shareError, message].compactMap { $0 }.joined(separator: "\n")
                        }
                    }
                    share.shareLoading = false
                } catch {
                    guard !Task.isCancelled, share.shareRequestID == requestID,
                          cloudAccounts.revision == accountRevision else { return }
                    share.shareError = error.localizedDescription + (account == nil
                        ? " 如网盘要求登录，请登录\(reference.cloud.title)账号后重新解析。" : "")
                    share.shareLoading = false
                }
            }
        } catch {
            share.shareError = error.localizedDescription
        }
    }

    private func loadShareDirectory(_ path: [CloudShareDirectory], resetFilter: Bool = true) {
        guard let reference = share.shareReference, let token = share.shareToken, let directory = path.last,
              let client = share.shareClient else {
            share.shareError = "无法读取分享，请重新解析。"
            return
        }
        cancelShareRequest()
        let requestID = share.shareRequestID
        let accountRevision = cloudAccounts.revision
        share.shareLoading = true
        share.shareError = nil
        share.shareRequest = Task { @MainActor in
            do {
                let entries = try await client.list(share: reference, token: token, directory: directory.id)
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                share.sharePath = path
                share.shareEntries = entries
                share.selectedEntries = []
                if resetFilter { share.filter = "" }
                share.scrollTarget = nil
                share.shareLoading = false
            } catch {
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                share.shareError = error.localizedDescription + (share.shareAccountID == nil
                    ? " 如网盘要求登录，请登录\(reference.cloud.title)账号后重新解析。" : "")
                share.shareLoading = false
            }
        }
    }

    private var pageTitle: String {
        switch sidebar.selection {
        case .accounts: return "账号"
        case .diagnostics: return "日志"
        case .settings: return "设置"
        case .tasks: return "任务"
        case .downloads, .none: return "下载"
        }
    }

    private var settingsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageHeading(title: "设置", subtitle: "调整下载与界面偏好。")

                SurfaceCard {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("下载", systemImage: "arrow.down.circle")
                            .font(.headline)
                        HStack(spacing: 12) {
                            Text("保存位置")
                            Spacer(minLength: 8)
                            Text(manager.directory.path)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Button("更改…") { manager.chooseDirectory() }
                        }
                        HStack(spacing: 12) {
                            Text("性能模式")
                            Spacer(minLength: 8)
                            Picker("性能模式", selection: Binding(
                                get: { manager.performance.tier },
                                set: { tier in
                                    if tier == .overload && manager.performance.tier != .overload {
                                        sidebar.dialog = AppDialog(
                                            title: "启用超载模式",
                                            message: "超载模式允许单文件最多 2048 路连接。高并发可能触发网盘限流、临时封禁或降低磁盘性能。",
                                            confirmTitle: "启用",
                                            cancelTitle: "取消",
                                            destructive: true
                                        ) {
                                            var value = manager.performance
                                            value.tier = .overload
                                            manager.setPerformance(value)
                                        }
                                    } else {
                                        var value = manager.performance
                                        value.tier = tier
                                        value.connections = min(value.connections, tier.ceiling)
                                        manager.setPerformance(value)
                                    }
                                })) {
                                ForEach(DownloadPerformanceTier.allCases) { tier in
                                    Text(tier.title).tag(tier)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                        HStack {
                            Text("单文件并发上限")
                            Spacer()
                            TextField("单文件并发上限", value: Binding(
                                get: { manager.performance.connections },
                                set: { connections in
                                    var value = manager.performance
                                    value.connections = connections
                                    manager.setPerformance(value)
                                }), format: .number)
                                .labelsHidden()
                                .frame(width: 80)
                            Stepper("", value: Binding(
                                get: { manager.performance.connections },
                                set: { connections in
                                    var value = manager.performance
                                    value.connections = connections
                                    manager.setPerformance(value)
                                }), in: 1...manager.performance.tier.ceiling)
                                .labelsHidden()
                            Text("路 / 最多 \(manager.performance.tier.ceiling) 路")
                                .foregroundStyle(.secondary)
                        }
                        Text("设置对新启动或继续的任务生效。高并发可能触发网盘限流或影响磁盘性能，实际并发可能较低。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let error = manager.performanceError {
                            Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                }

                SurfaceCard {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("外观", systemImage: "paintpalette")
                            .font(.headline)
                        HStack(spacing: 12) {
                            Text("界面外观")
                            Spacer(minLength: 8)
                            Picker("界面外观", selection: $appearance) {
                                ForEach(AppAppearance.allCases) { option in
                                    Text(option.title).tag(option)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }

    private var accountsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageHeading(title: "账号", subtitle: "登录网盘后可浏览文件和下载分享。")

                if let error = cloudAccounts.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                SurfaceCard {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("网盘", systemImage: "cloud")
                            .font(.headline)
                        Text("分别管理各网盘的账号；分享链接会自动使用对应网盘的账号。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 16)],
                                  alignment: .leading, spacing: 16) {
                            ForEach(CloudProvider.allCases, id: \.self) { provider in
                                providerAccountCard(provider)
                            }
                        }
                    }
                }

                accountDetails

                SurfaceCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("提示", systemImage: "info.circle")
                            .font(.headline)
                        Text("登录凭证保存在这台 Mac 的钥匙串中；阿里自动续期还会保存隔离的网页会话。")
                        Text("继续下载使用任务绑定的账号；尚未转存的分享任务重新下载时使用该网盘当前选中的账号。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }

    private var accountDetails: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 16) {
                Label("账号状态", systemImage: "person.crop.circle")
                    .font(.headline)
                ForEach(CloudProvider.allCases, id: \.self) { provider in
                    ProviderAccountStatus(provider: provider, accounts: cloudAccounts)
                    if provider != CloudProvider.allCases.last {
                        Divider()
                    }
                }
            }
        }
    }

    private func providerAccountCard(_ provider: CloudProvider) -> some View {
        let providerAccounts = cloudAccounts.accounts.filter { $0.cloud == provider }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(provider.title.hasSuffix("网盘") ? provider.title : "\(provider.title)网盘").font(.headline)
                Spacer()
                Text(providerAccounts.isEmpty ? "未添加" : "已添加")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(providerAccounts.isEmpty ? "添加账号后即可使用" : "已添加 \(providerAccounts.count) 个账号")
                .font(.caption)
                .foregroundStyle(.secondary)
            Menu {
                ForEach(providerAccounts) { account in
                    Button {
                        selectAccount(account.id)
                    } label: {
                        if account.id == cloudAccounts.account(for: provider)?.id {
                            Label(account.name, systemImage: "checkmark")
                        } else {
                            Text(account.name)
                        }
                    }
                }
            } label: {
                Text("账号列表").frame(maxWidth: .infinity)
            }
            .disabled(providerAccounts.isEmpty)
            if provider == .quark {
                Menu("登录账号") {
                    Button("夸克 App 扫码登录") {
                        cloudAccounts.loginMethod = .qr
                        cloudAccounts.showingLogin = true
                    }
                    Button("网页登录") {
                        cloudAccounts.loginMethod = .web(provider)
                        cloudAccounts.showingLogin = true
                    }
                }
            } else {
                Button("登录账号") {
                    cloudAccounts.loginMethod = .web(provider)
                    cloudAccounts.showingLogin = true
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor).opacity(0.4))
        }
    }

    private func selectAccount(_ id: String) {
        do { try cloudAccounts.select(id) }
        catch { cloudAccounts.error = error.localizedDescription }
    }

    @ViewBuilder
    private func providerIcon(_ provider: CloudProvider) -> some View {
        if let url = Bundle.module.url(forResource: providerIconName(provider),
                                       withExtension: "png",
                                       subdirectory: "ProviderIcons"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: cloudProviderFallbackIcon(provider))
                .font(.caption)
        }
    }

    private func providerIconName(_ provider: CloudProvider) -> String {
        switch provider {
        case .quark: return "quark"
        case .uc: return "uc"
        case .aliyun: return "aliyun"
        case .xunlei: return "xunlei"
        case .pikpak: return "pikpak"
        case .tianyi: return "tianyi"
        case .pan115: return "pan115"
        case .baidu: return "baidu"
        case .mobile: return "mobile"
        }
    }

    private func cloudProviderFallbackIcon(_ provider: CloudProvider) -> String {
        switch provider {
        case .baidu: return "pawprint"
        case .mobile: return "iphone"
        default: return "cloud"
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08))
    }

    private func addDownload() {
        if manager.add(manager.input) {
            sidebar.showToast("下载任务已添加")
            manager.input = ""
        }
    }
}

@MainActor
private final class AliyunRenewalViewState: ObservableObject {
    @Published var renewing = false
    @Published var notice: String?
}

private struct ProviderAccountStatus: View {
    let provider: CloudProvider
    @ObservedObject var accounts: CloudAccounts
    @StateObject private var capacity = CloudCapacityModel()
    @StateObject private var renewal = AliyunRenewalViewState()

    var body: some View {
        let account = accounts.account(for: provider)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(provider == .quark ? Color.blue : Color.orange)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(provider.title.hasSuffix("网盘") ? provider.title : "\(provider.title)网盘")
                            .font(.subheadline.weight(.medium))
                        Text(account == nil ? "未添加" : "已添加")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(account?.name ?? "尚未添加账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let account {
                    if provider == .baidu {
                        Button("打开网页") {
                            accounts.loginMethod = .baiduPage(URL(string: BaiduProvider.home)!, account.baiduWebSessionID)
                            accounts.showingLogin = true
                        }
                    }
                    if provider == .aliyun {
                        Button(renewal.renewing ? "续期中…" : "续期") {
                            guard let credential = account.aliyunCredential else {
                                accounts.error = "阿里账号凭证不可用，请重新登录原账号。"
                                return
                            }
                            renewal.renewing = true
                            renewal.notice = nil
                            Task { @MainActor in
                                do {
                                    _ = try await AliyunRenewal.renewCurrent(accountID: account.id,
                                                                            previousToken: credential.accessToken,
                                                                            manual: true)
                                    if accounts.account(for: .aliyun)?.id == account.id {
                                        renewal.notice = "阿里云盘凭证已验证或续期。"
                                    }
                                    capacity.refreshID = UUID()
                                } catch {
                                    accounts.error = "阿里云盘续期失败：\(error.localizedDescription)"
                                }
                                renewal.renewing = false
                            }
                        }
                        .disabled(renewal.renewing)
                    }
                    Menu("切换") {
                        ForEach(accounts.accounts.filter { $0.cloud == provider }) { candidate in
                            Button {
                                do { try accounts.select(candidate.id) }
                                catch { accounts.error = error.localizedDescription }
                            } label: {
                                if candidate.id == account.id {
                                    Label(candidate.name, systemImage: "checkmark")
                                } else {
                                    Text(candidate.name)
                                }
                            }
                        }
                    }
                    Button("移除") {
                        do { try accounts.remove(account.id) }
                        catch { accounts.error = error.localizedDescription }
                    }
                }
            }
            if let notice = renewal.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if account != nil {
                if provider == .baidu, let value = capacity.capacity {
                    Text(value.displayName.map { "已登录 · \($0)" } ?? "已登录")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Label("网盘容量", systemImage: "externaldrive")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if capacity.loading {
                        ProgressView().controlSize(.small)
                        Text("正在读取…").foregroundStyle(.secondary)
                    } else if let value = capacity.capacity {
                        Text(provider == .baidu ? value.estimatedDescription : value.description).monospacedDigit()
                    } else {
                        Text("暂不可用").foregroundStyle(.secondary)
                    }
                    Button("刷新") { capacity.refreshID = UUID() }
                        .disabled(capacity.loading)
                }
                .font(.caption)
                if let error = capacity.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .task(id: [accounts.revision, capacity.refreshID]) {
            await capacity.load(account: accounts.account(for: provider))
        }
        .onChange(of: accounts.revision) { _ in renewal.notice = nil }
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct PageHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.title2.weight(.semibold))
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct SurfaceCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.5))
            }
    }
}

private struct DownloadFieldModifier: ViewModifier {
    let width: CGFloat?
    let height: CGFloat
    let trailingInset: CGFloat

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.leading, 12)
            .padding(.trailing, 12 + trailingInset)
            .frame(width: width, height: height)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1)
            }
    }
}

private extension View {
    func downloadField(width: CGFloat? = nil, height: CGFloat = 42, trailingInset: CGFloat = 0) -> some View {
        modifier(DownloadFieldModifier(width: width, height: height, trailingInset: trailingInset))
    }
}

private struct DownloadPrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = 32
    var minWidth: CGFloat? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 14)
            .frame(minWidth: minWidth)
            .frame(height: height)
            .foregroundStyle(.white)
            .background(
                Color.accentColor.opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

private struct DownloadSecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = 32
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 12)
            .frame(height: height)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .background(
                Color(nsColor: .controlBackgroundColor)
                    .opacity(configuration.isPressed ? 0.7 : 1),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(isEnabled ? 1 : 0.55)
    }
}

struct DownloadRow: View {
    let item: DownloadItem
    let selected: Bool
    @ObservedObject var manager: DownloadManager
    let speed: Int64?
    let openFile: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: item.status == .completed ? "checkmark.circle.fill" : "doc")
                    .foregroundStyle(statusColor)
                Text(item.name).fontWeight(.medium).lineLimit(1)
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .truncationMode(.middle).help(item.name)
                Spacer()
                if item.status == .downloading, let speed {
                    Text(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text(item.status.label).font(.caption.weight(.medium))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(statusColor.opacity(0.1), in: Capsule())
            }
            HStack(spacing: 10) {
                if item.status == .downloading {
                    Text(item.segments.map { "\($0.count) 路分片" } ?? "单连接")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let progress {
                    ProgressView(value: progress).tint(statusColor)
                } else if item.status == .downloading {
                    ProgressView().progressViewStyle(.linear)
                } else { Spacer() }
                Text(byteDescription).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let progress {
                    Text(progress, format: .percent.precision(.fractionLength(1)))
                        .font(.caption.monospacedDigit().weight(.medium))
                }
            }
            HStack {
                Spacer()
                switch item.status {
                case .downloading:
                    Button("暂停") { manager.pause(item.id) }
                    Button("取消") { manager.cancel(item.id) }
                case .waitingRetry:
                    Button("立即重试") { manager.retryNow(item.id) }
                        .disabled(item.retryNotBefore.map { $0 > Date() } ?? false)
                    Button("暂停") { manager.pause(item.id) }
                    Button("取消") { manager.cancel(item.id) }
                case .paused:
                    Button("继续") { manager.resume(item.id) }
                    Button("取消") { manager.cancel(item.id) }
                case .completed:
                    Button("打开") { openFile() }
                    Button("定位") { manager.reveal(item.id) }.help("在 Finder 中显示文件")
                    if item.cloudShare?.copiedFileID != nil {
                        Button("重试清理副本") { retryShareCleanup() }
                        Button("确认已清理") { confirmCopyRemoved() }
                    }
                case .failed, .cancelled:
                    if item.canResumeFailed {
                        Button("继续") { manager.resume(item.id) }
                            .help("保留现有进度并重新获取下载链接；能否续传取决于服务器。")
                    }
                    if manager.isCleaningCopy(item.id) {
                        Text("正在清理网盘副本…").foregroundStyle(.secondary)
                    } else {
                        Button("重新下载") { manager.retry(item.id) }
                            .help("清除未完成文件并从头下载。尚未转存的分享任务使用该网盘当前选中的账号。")
                        Button("删除并移除", role: .destructive) {
                            confirmTaskRemoval([item.id], manager: manager)
                        }
                    }
                case .pausing, .cancelling, .finishing:
                    EmptyView()
                }
                if item.cloudShare?.phase == .transferRequested && item.status != .downloading
                    && item.status != .pausing && item.status != .cancelling {
                    Button("确认后重新转存") { confirmTransferAbsent() }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let error = item.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if let notice = item.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if let notice = item.spaceNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if let notice = item.retryNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if item.status == .cancelled && manager.isCleaningCopy(item.id) {
                EmptyView()
            } else if let error = item.cloudShare?.cleanupError {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if item.status == .completed, item.cloudShare?.copiedFileID != nil {
                Text("正在清理或等待清理网盘副本，任务记录暂不能清除。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if item.status == .cancelled, item.cloudShare?.copiedFileID != nil {
                Text("网盘副本已保留，点击「删除并移除」可选择是否删除副本。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if item.status != .completed, item.cloudShare?.copiedFileID != nil {
                Text("已保留网盘副本；如不再需要，请在对应临时目录中手动删除。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.5),
                        lineWidth: selected ? 2 : 1)
        }
        .shadow(color: selected ? Color.accentColor.opacity(0.18) : .clear,
                radius: selected ? 3 : 0, y: selected ? 1 : 0)
        .padding(.vertical, 3)
    }

    private var statusColor: Color {
        switch item.status {
        case .completed: return .green
        case .failed: return .red
        case .paused, .waitingRetry: return .orange
        case .cancelled, .cancelling: return .secondary
        default: return .accentColor
        }
    }

    private var total: Int64 {
        item.expected > 0 ? item.expected : (item.cloudShare?.fileSize ?? item.cloudDrive?.fileSize ?? 0)
    }

    private var progress: Double? {
        if item.status == .completed { return 1 }
        guard total > 0 else { return nil }
        return min(1, max(0, Double(item.received) / Double(total)))
    }

    private func retryShareCleanup() {
        if item.cloudShare?.cleanupRequiresInspection == true {
            let alert = NSAlert()
            alert.messageText = "确认重试清理副本？"
            alert.informativeText = "上次清理结果可能不确定。请先检查创建任务的原账号回收站和临时目录，确认副本仍需清理。"
            alert.addButton(withTitle: "确认重试")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        manager.retryShareCleanup(item.id)
    }

    private func confirmCopyRemoved() {
        let alert = NSAlert()
        alert.messageText = "确认网盘副本已清理？"
        alert.informativeText = "请先检查创建任务的\(item.cloud.title)账号，确认本次转存的副本已被移除。此操作不会删除任何网盘文件。"
        alert.addButton(withTitle: "已确认")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { manager.confirmShareCopyRemoved(item.id) }
    }

    private func confirmTransferAbsent() {
        let alert = NSAlert()
        alert.messageText = "确认没有遗留转存副本？"
        alert.informativeText = "上次请求可能已在创建任务的\(item.cloud.title)账号中创建副本。请先检查 Kiki-\(item.id.uuidString) 临时目录并处理遗留副本，否则重试可能产生重复文件。"
        alert.addButton(withTitle: "已检查")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { manager.confirmShareTransferAbsent(item.id) }
    }

    private var byteDescription: String {
        let received = ByteCountFormatter.string(fromByteCount: item.received, countStyle: .file)
        guard total > 0 else { return received }
        return "\(received) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
    }
}
