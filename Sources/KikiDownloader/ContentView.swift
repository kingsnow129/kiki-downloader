import AppKit
import SwiftUI
import Vision
import UniformTypeIdentifiers

private enum SidebarSection: Hashable {
    case downloads, tasks, accounts, diagnostics, settings, about
}

private enum DownloadTab: Hashable {
    case direct, share, drive
}

private struct AppToast: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

private enum DirectLinkOrigin {
    case drive(accountID: String, provider: CloudProvider)
    case share(accountID: String, reference: CloudShareReference)
}

private struct DirectLinkResult: Identifiable {
    let id = UUID()
    let items: [DirectLinkItem]
    let provider: CloudProvider
    let origin: DirectLinkOrigin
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
private final class DirectLinkSheetState: ObservableObject {
    @Published var format: DirectLinkFormat = .plain
    @Published var error: String?
    @Published var notice: String?
}

private struct DirectLinkSheet: View {
    let result: DirectLinkResult
    let onDownload: () -> String?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = DirectLinkSheetState()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("获取直链").font(.headline)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Text("共 \(result.items.count) 个文件 · 直链可能过期或包含凭证，请勿随意分享")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("导出格式", selection: $state.format) {
                ForEach(DirectLinkFormat.allCases) { value in Text(value.rawValue).tag(value) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(result.items.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 12) {
                            Image(systemName: "doc")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.file.entry.name).font(.callout.weight(.medium)).lineLimit(1)
                                let details = item.file.subdirectories
                                    + (item.file.entry.size.map {
                                        [ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)]
                                    } ?? [])
                                if !details.isEmpty {
                                    Text(details.joined(separator: " / "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.45),
                                    in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .frame(minHeight: 120, maxHeight: 280)
            Text(state.format == .plain
                 ? "纯直链不含 Cookie，部分网盘需要额外的下载凭证。"
                 : state.format == .motrix
                    ? "按字段粘贴到 Motrix；请留意 Cookie 和重定向的风险。"
                    : "命令可能包含完整 Cookie，并按下载器默认规则跟随重定向。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = state.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if let notice = state.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("下载文件") { state.error = onDownload() }
                    .buttonStyle(DownloadSecondaryButtonStyle())
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(DownloadSecondaryButtonStyle())
                Button("复制") { copy() }
                    .buttonStyle(DownloadSecondaryButtonStyle())
                Button("导出直链") { export() }
                    .buttonStyle(DownloadPrimaryButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func confirmSensitiveExport() -> Bool {
        guard state.format != .plain, result.items.contains(where: { $0.cookie != nil }) else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "导出内容包含 Cookie"
        alert.informativeText = "导出内容可能包含完整的账号 Cookie，重定向时 Cookie 可能发送给其他地址。请确认链接来源可信，不要分享导出文件、剪贴板内容或终端历史。"
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func copy() {
        guard confirmSensitiveExport() else { return }
        let text = formatDirectLinks(result.items, provider: result.provider, format: state.format)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            state.error = "无法写入系统剪贴板。"
            return
        }
        state.error = nil
        state.notice = "已复制 \(result.items.count) 条。"
    }

    private func export() {
        guard confirmSensitiveExport() else { return }
        let panel = NSSavePanel()
        panel.nameFieldLabel = "导出文件"
        panel.nameFieldStringValue = "Kiki-直链.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try writeDirectLinkExport(formatDirectLinks(result.items, provider: result.provider, format: state.format), to: url)
            state.error = nil
            state.notice = "已导出 \(result.items.count) 条。"
        } catch {
            state.error = "无法导出直链：\(error.localizedDescription)"
        }
    }
}

private struct QRScannerSheet: View {
    @ObservedObject var share: CloudShareViewState

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("识别二维码")
                    .font(.headline)
                Spacer()
                Button {
                    share.showingQRScanner = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                    .foregroundStyle(Color.secondary.opacity(0.45))
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )

                if let image = share.qrImage {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(12)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "qrcode")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("拖入图片，或按 ⌘+V 粘贴")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("支持 PNG / JPG / BMP / GIF / WebP")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(height: 220)
            .onDrop(of: [UTType.image.identifier, UTType.fileURL.identifier], isTargeted: nil) { providers in
                loadDroppedImage(providers)
                return true
            }

            if let error = share.qrError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Button("选择图片…") { chooseQRImage() }
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
                Button("粘贴") { pasteQRImage() }
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
                    .keyboardShortcut("v", modifiers: .command)
                Spacer()
                Button("识别") { recognizeQRImage() }
                    .disabled(share.qrImage == nil)
                    .buttonStyle(DownloadPrimaryButtonStyle(height: 32, minWidth: 76))
            }
        }
        let panel = content.padding(20)
        return panel.frame(width: 390)
    }

    private func chooseQRImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .gif, .bmp, .tiff, .pdf]
        guard panel.runModal() == .OK, let url = panel.url,
              let image = NSImage(contentsOf: url) else { return }
        share.qrImage = image
        share.qrError = nil
    }

    private func pasteQRImage() {
        if let image = NSPasteboard.general.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage {
            share.qrImage = image
            share.qrError = nil
        } else {
            share.qrError = "剪贴板中没有图片。"
        }
    }

    private func loadDroppedImage(_ providers: [NSItemProvider]) {
        guard let provider = providers.first else {
            share.qrError = "拖入的不是可读取的图片。"
            return
        }
        if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { image, _ in
                if let image = image as? NSImage {
                    Task { @MainActor in
                        share.qrImage = image
                        share.qrError = nil
                    }
                }
            }
            return
        }
        provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
            guard let url, let image = NSImage(contentsOf: url) else { return }
            Task { @MainActor in
                share.qrImage = image
                share.qrError = nil
            }
        }
    }

    private func recognizeQRImage() {
        guard let cgImage = share.qrImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            share.qrError = "无法读取图片内容。"
            return
        }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let payload = request.results?
                .compactMap { $0.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            guard let payload else {
                share.qrError = "没有识别到二维码，请换一张更清晰的图片。"
                return
            }
            share.shareInput = payload
            share.shareError = nil
            share.shareNotice = nil
            share.showingQRScanner = false
        } catch {
            share.qrError = "识别失败：\(error.localizedDescription)"
        }
    }
}

@MainActor
private final class ShareLinkClearButtonState: ObservableObject {
    @Published var hovering = false
}

private struct SearchOutsideClickMonitor: NSViewRepresentable {
    let isExpanded: Binding<Bool>
    let filter: Binding<String>
    let onOutside: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isExpanded: isExpanded, filter: filter, onOutside: onOutside)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.install()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.isExpanded = isExpanded
        context.coordinator.filter = filter
        context.coordinator.onOutside = onOutside
    }

    final class Coordinator {
        var isExpanded: Binding<Bool>
        var filter: Binding<String>
        var onOutside: () -> Void
        weak var view: NSView?
        private var monitor: Any?

        init(isExpanded: Binding<Bool>, filter: Binding<String>, onOutside: @escaping () -> Void) {
            self.isExpanded = isExpanded
            self.filter = filter
            self.onOutside = onOutside
        }

        deinit {
            remove()
        }

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent) {
            guard isExpanded.wrappedValue, filter.wrappedValue.isEmpty,
                  let view, let window = view.window else { return }
            let viewRect = view.convert(view.bounds, to: nil)
            let screenRect = window.convertToScreen(viewRect)
            let locationInScreen = window.convertPoint(toScreen: event.locationInWindow)
            guard !screenRect.contains(locationInScreen) else { return }
            onOutside()
            isExpanded.wrappedValue = false
        }
    }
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

private struct DownloadEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(Color.accentColor.opacity(0.65))
                .symbolVariant(.none)
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.primary)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

private struct ProviderAccountSelection: Identifiable {
    let provider: CloudProvider
    var id: String { provider.rawValue }
}

private struct ThreadSelection: Identifiable {
    let provider: CloudProvider?
    var id: String { provider?.rawValue ?? "direct" }
    var title: String { provider?.title ?? "普通下载" }
}

private final class ThreadWheelState: ObservableObject {
    @Published var scrollOffset: CGFloat = 0
    var scrollEnd: DispatchWorkItem?
}

private struct ThreadPresetWheel: View {
    let presets: [Int]
    let selection: Int
    let onSelect: (Int) -> Void
    @GestureState private var dragOffset: CGFloat = 0
    @StateObject private var state = ThreadWheelState()

    private let itemWidth: CGFloat = 64

    private var selectedIndex: Int { presets.firstIndex(of: selection) ?? 0 }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.5))
                    }

                HStack(spacing: 0) {
                    ForEach(Array(presets.enumerated()), id: \.offset) { index, value in
                        let selected = value == selection
                        let distance = CGFloat(index - selectedIndex)
                        let isSide = abs(distance) == 1
                        Text("\(value)")
                            .font(.system(size: selected ? 18 : (isSide ? 13 : 11),
                                          weight: selected ? .semibold : .regular,
                                          design: .rounded).monospacedDigit())
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .frame(width: itemWidth, height: 54)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 9)
                                        .fill(Color(nsColor: .controlBackgroundColor))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 9)
                                                .stroke(Color.accentColor.opacity(0.55), lineWidth: 1)
                                        }
                                }
                            }
                            .scaleEffect(isSide ? 0.92 : (selected ? 1 : 0.78))
                            .opacity(distance == 0 ? 1 : (abs(distance) == 1 ? 0.65 : 0.28))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                state.scrollEnd?.cancel()
                                state.scrollEnd = nil
                                state.scrollOffset = 0
                                onSelect(value)
                            }
                    }
                }
                .frame(width: geometry.size.width, alignment: .leading)
                .offset(x: geometry.size.width / 2 - itemWidth / 2
                        - CGFloat(selectedIndex) * itemWidth + state.scrollOffset + dragOffset)
            }
            .clipped()
            .background(ThreadWheelScrollCapture { delta in
                state.scrollEnd?.cancel()
                state.scrollOffset = boundedOffset(state.scrollOffset + delta)
                let work = DispatchWorkItem {
                    snap(offset: state.scrollOffset)
                    state.scrollOffset = 0
                    state.scrollEnd = nil
                }
                state.scrollEnd = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
            })
            .gesture(
                DragGesture()
                    .updating($dragOffset) { value, state, _ in
                        state = boundedOffset(value.translation.width)
                    }
                    .onChanged { _ in
                        state.scrollEnd?.cancel()
                        state.scrollEnd = nil
                        state.scrollOffset = 0
                    }
                    .onEnded { value in
                        snap(offset: value.predictedEndTranslation.width)
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("并发连接数")
            .accessibilityValue("\(selection) 路")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: onSelect(presets[min(selectedIndex + 1, presets.count - 1)])
                case .decrement: onSelect(presets[max(selectedIndex - 1, 0)])
                @unknown default: break
                }
            }
        }
        .frame(height: 64)
    }

    private func boundedOffset(_ offset: CGFloat) -> CGFloat {
        min(CGFloat(selectedIndex) * itemWidth,
            max(-CGFloat(presets.count - 1 - selectedIndex) * itemWidth, offset))
    }

    private func snap(offset: CGFloat) {
        let steps = Int((boundedOffset(offset) / itemWidth).rounded())
        let index = min(presets.count - 1, max(0, selectedIndex - steps))
        withAnimation(.easeOut(duration: 0.18)) { onSelect(presets[index]) }
    }
}

private struct ThreadWheelScrollCapture: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> ScrollCaptureView {
        let view = ScrollCaptureView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ view: ScrollCaptureView, context: Context) {
        view.onScroll = onScroll
    }

    static func dismantleNSView(_ view: ScrollCaptureView, coordinator: ()) {
        view.removeMonitor()
    }

    final class ScrollCaptureView: NSView {
        var onScroll: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
                    ? event.scrollingDeltaX : event.scrollingDeltaY
                if delta != 0 { self.onScroll?(event.hasPreciseScrollingDeltas ? delta : delta * 64) }
                return nil
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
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

    var hint: String {
        switch self {
        case .system: return "跟随系统自动切换"
        case .light: return "始终使用浅色界面，不受系统设置影响。"
        case .dark: return "始终使用深色界面，不受系统设置影响。"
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

struct AppearanceColorPreview: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            swatch("页面底", color: Color(nsColor: .windowBackgroundColor), outlined: true)
            swatch("卡片", color: Color(nsColor: .controlBackgroundColor), outlined: true)
            swatch("主色", color: .primary)
            swatch("正文", color: .secondary)
        }
    }

    private func swatch(_ title: String, color: Color, outlined: Bool = false) -> some View {
        VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 7)
                .fill(color)
                .frame(width: 32, height: 32)
                .overlay {
                    if outlined {
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.5))
                    }
                }
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

@MainActor
private final class SidebarState: ObservableObject {
    @Published var selection: SidebarSection? = .downloads
    @Published var downloadTab: DownloadTab = .direct
    @Published var dialog: AppDialog?
    @Published var toast: AppToast?
    @Published var accountManager: ProviderAccountSelection?
    @Published var loginOptions: ProviderAccountSelection?
    @Published var diskMediaSheet = false
    @Published var threadSelection: ThreadSelection?
    @Published var threadDraft = 4
    @Published var diskMediaDraft = DiskMediaMode.auto
    @Published var confirmDiskMedia = false
    @Published var directLinks: DirectLinkResult?

    func showToast(_ message: String) {
        toast = AppToast(message: message)
    }
}

@MainActor
private final class CloudShareViewState: ObservableObject {
    @Published var shareInput = ""
    var previousShareInput = ""
    var clipboard = ClipboardShareDetector()
    @Published var sharePasscode = ""
    @Published var shareReference: CloudShareReference?
    @Published var shareToken: String?
    @Published var shareAccountID: String?
    @Published var sharePath: [CloudShareDirectory] = [.root]
    @Published var shareEntries: [CloudFileEntry] = []
    @Published var selectedEntries: Set<String> = []
    @Published var filter = ""
    @Published var scrollTarget: String?
    @Published var shareError: String?
    @Published var shareNotice: String?
    @Published var shareLoading = false
    @Published var fetchingLinks = false
    @Published var libraryPanel: ShareLibraryPanel?
    @Published var libraryError: String?
    @Published var showingQRScanner = false
    @Published var qrImage: NSImage?
    @Published var qrError: String?
    @Published var searchExpanded = false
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
    @Published var searchExpanded = false
    @Published var error: String?
    @Published var loading = false
    @Published var fetchingLinks = false
    var request: Task<Void, Never>?
    var requestID = UUID()
    var locations = CloudDriveLocations()

    var filteredEntries: [CloudFileEntry] { filterShareEntries(entries, query: filter) }
}

@MainActor
private final class VLCSettingsStatus: ObservableObject {
    @Published var ready = false
    @Published var detail = "正在检测 VLC…"

    func detect() {
        do {
            let bundle = try VLCLibrary.installedBundle()
            let version = Bundle(url: bundle)?.infoDictionary?["CFBundleShortVersionString"] as? String
            ready = true
            detail = version.map { "已检测到官方 VLC \($0)" } ?? "已检测到官方 VLC"
        } catch {
            ready = false
            detail = "未检测到可用的官方 VLC"
        }
    }
}

struct ContentView: View {
    @ObservedObject var manager: DownloadManager
    @ObservedObject var cloudAccounts: CloudAccounts
    @ObservedObject var shareLibrary: CloudShareLibrary
    @Binding var appearance: AppAppearance
    @FocusState private var shareSearchFocused: Bool
    @FocusState private var driveSearchFocused: Bool
    @StateObject private var sidebar = SidebarState()
    @StateObject private var share = CloudShareViewState()
    @StateObject private var drive = CloudDriveViewState()
    @StateObject private var vlcStatus = VLCSettingsStatus()
    @AppStorage(CloseAction.key) private var closeAction: CloseAction = .ask
    @AppStorage("clipboardAutoParse") private var clipboardAutoParse = false
    // macOS sends no notification for clipboard changes.
    private static let clipboardTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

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
                        Label("关于", systemImage: "info.circle")
                            .tag(SidebarSection.about)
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
                case .about:
                    AboutView()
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
        .onReceive(Self.clipboardTimer) { _ in parseCopiedShare() }
        .onChange(of: cloudAccounts.revision) { _ in
            sidebar.directLinks = nil
            cancelShareRequest()
            if share.shareAccountID != nil || share.shareReference == nil {
                share.shareReference = nil
                share.shareToken = nil
                share.shareAccountID = nil
                share.shareClient = nil
                share.sharePath = [.root]
                share.shareEntries = []
                share.selectedEntries = []
                share.filter = ""
                share.searchExpanded = false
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
            drive.searchExpanded = false
            drive.error = nil
            drive.locations.retain(accountIDs: Set(cloudAccounts.accounts.map(\.id)))
            if sidebar.downloadTab == .drive {
                loadDriveDirectory(drive.locations.path(for: cloudAccounts.selectedID))
            }
        }
        .onChange(of: sidebar.downloadTab) { tab in
            if tab == .drive, drive.accountID == nil {
                loadDriveDirectory(drive.locations.path(for: cloudAccounts.selectedID))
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
            case .pan115Cookie:
                Pan115CookieLoginView(accounts: cloudAccounts)
            }
        }
        .sheet(item: $share.libraryPanel) { panel in
            shareLibrarySheet(panel)
        }
        .sheet(item: $sidebar.accountManager) { selection in
            accountManagerSheet(selection.provider)
        }
        .sheet(item: $sidebar.loginOptions) { selection in
            loginOptionsSheet(selection.provider)
        }
        .sheet(isPresented: $sidebar.diskMediaSheet) {
            diskMediaSheet
        }
        .sheet(item: $sidebar.threadSelection) { selection in
            threadSelectionSheet(selection)
        }
        .sheet(isPresented: $share.showingQRScanner, onDismiss: {
            share.qrImage = nil
            share.qrError = nil
        }) {
            QRScannerSheet(share: share)
        }
        .sheet(item: $sidebar.dialog) { dialog in
            AppDialogView(dialog: dialog) {
                sidebar.dialog = nil
            }
        }
        .sheet(item: $sidebar.directLinks) { result in
            DirectLinkSheet(result: result, onDownload: {
                let files = result.items.map(\.file)
                let added: Bool
                switch result.origin {
                case .drive(let accountID, let provider):
                    added = manager.addDriveFiles(files, accountID: accountID, provider: provider)
                case .share(let accountID, let reference):
                    added = manager.addShares(reference, files: files, accountID: accountID)
                }
                if added {
                    sidebar.directLinks = nil
                    sidebar.selection = .tasks
                }
                return added ? nil : (manager.inputError ?? "无法创建下载任务。")
            })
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
                        .onAppear { share.previousShareInput = share.shareInput }
                        .onChange(of: share.shareInput) { input in
                            let previous = share.previousShareInput
                            share.previousShareInput = input
                            if let code = autofilledSharePasscode(previous: previous, input: input,
                                                                  currentPasscode: share.sharePasscode) {
                                share.sharePasscode = code
                            }
                        }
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
                                    share.sharePath = [.root]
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
                    Button {
                        share.qrError = nil
                        share.showingQRScanner = true
                    } label: {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 16, weight: .regular))
                    }
                    .frame(width: 36, height: 42)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .help("识别二维码")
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
            }
        }
    }

    private var shareBrowser: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(share.sharePath.enumerated()), id: \.offset) { index, component in
                                if index > 0 { Text("/").foregroundStyle(.secondary) }
                                if index == share.sharePath.count - 1 {
                                    Label(component.name, systemImage: "folder")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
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
                    if share.searchExpanded || !share.filter.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(.secondary)
                            TextField("搜索当前目录", text: $share.filter)
                                .textFieldStyle(.plain)
                                .frame(width: 138)
                                .focused($shareSearchFocused)
                                .onChange(of: shareSearchFocused) { focused in
                                    if !focused, share.filter.isEmpty {
                                        share.searchExpanded = false
                                    }
                                }
                                .onSubmit {
                                    if share.filter.isEmpty { share.searchExpanded = false }
                                }
                        }
                        .downloadField(width: 176, height: 32)
                        .background {
                            SearchOutsideClickMonitor(
                                isExpanded: $share.searchExpanded,
                                filter: $share.filter,
                                onOutside: {
                                    shareSearchFocused = false
                                    share.searchExpanded = false
                                }
                            )
                        }
                        .onExitCommand {
                            if share.filter.isEmpty { share.searchExpanded = false }
                        }
                    } else {
                        Button {
                            share.searchExpanded = true
                            shareSearchFocused = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .regular))
                        }
                        .frame(width: 32, height: 32)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                    }
                    Button {
                        share.libraryError = nil
                        share.libraryPanel = .favorites
                    } label: {
                        Label("收藏", systemImage: "star")
                    }
                        .font(.system(size: 13))
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button {
                        share.libraryError = nil
                        share.libraryPanel = .history
                    } label: {
                        Label("解析历史", systemImage: "clock.arrow.circlepath")
                    }
                        .font(.system(size: 13))
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button {
                        loadShareDirectory(Array(share.sharePath.dropLast()))
                    } label: {
                        Label("上级", systemImage: "arrow.up")
                    }
                        .font(.system(size: 13))
                        .disabled(share.sharePath.count <= 1 || share.shareLoading)
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button {
                        loadShareDirectory(share.sharePath, resetFilter: false)
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                        .font(.system(size: 13))
                        .disabled(share.shareReference == nil || share.shareLoading)
                        .buttonStyle(DownloadSecondaryButtonStyle())
                }
                if share.shareReference != nil {
                    shareSelectAllButton
                }
                if share.shareLoading && share.shareReference == nil {
                    DownloadEmptyState(icon: "cloud",
                                       title: "正在加载",
                                       message: "正在读取分享目录…")
                } else if share.shareReference == nil {
                    DownloadEmptyState(icon: "cloud",
                                       title: "还没有内容",
                                       message: "粘贴分享链接解析，或切到「我的网盘」选择文件")
                } else if share.filteredEntries.isEmpty {
                    if share.shareLoading {
                        DownloadEmptyState(icon: "cloud",
                                           title: "正在加载",
                                           message: "正在读取当前目录…")
                    } else if share.shareEntries.isEmpty {
                        DownloadEmptyState(icon: "folder",
                                           title: "此目录为空",
                                           message: "当前目录中没有可显示的文件或文件夹")
                    } else {
                        DownloadEmptyState(icon: "magnifyingglass",
                                           title: "没有匹配的文件",
                                           message: "请修改搜索内容或清空搜索")
                    }
                } else {
                    ShareFileTable(entries: share.filteredEntries, selection: $share.selectedEntries,
                                   directoryID: share.sharePath.last?.id, scrollTarget: share.scrollTarget,
                                   isLoading: share.shareLoading, open: openShareDirectory,
                                   download: share.shareReference?.cloud == .baidu ? nil : { downloadShares($0) },
                                   favorite: favoriteSelectedEntry)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack(spacing: 8) {
                    if share.shareReference?.cloud == .baidu {
                        Text("百度分享支持浏览和收藏，暂不支持下载。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if share.shareReference?.cloud != .baidu {
                        Button("下载选中") { downloadShares(share.selectedEntries) }
                            .disabled(share.shareReference == nil || share.selectedEntries.isEmpty || share.shareLoading)
                            .buttonStyle(DownloadPrimaryButtonStyle())
                        Button("下载全部") { downloadShares(nil) }
                            .disabled(share.shareReference == nil || share.shareEntries.isEmpty || share.shareLoading)
                            .buttonStyle(DownloadSecondaryButtonStyle())
                        Button(share.fetchingLinks ? "获取中…" : "获取直链") { exportShareDirectLinks(share.selectedEntries) }
                            .disabled(share.shareReference == nil || share.selectedEntries.isEmpty || share.shareLoading)
                            .buttonStyle(DownloadSecondaryButtonStyle())
                    }
                }
                .padding(.top, share.shareReference == nil ? 24 : 24)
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
                    Spacer()
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(CloudProvider.allCases, id: \.self) { provider in
                            let selectedAccount = cloudAccounts.account(for: provider)
                            let selected = cloudAccounts.accounts.first(where: { $0.id == drive.accountID })?.cloud == provider
                            Button {
                                if let account = selectedAccount {
                                    selectAccount(account.id)
                                } else {
                                    sidebar.selection = .accounts
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    providerIcon(provider)
                                    Text(provider.title)
                                        .font(.callout.weight(selected ? .semibold : .regular))
                                }
                                .frame(height: 38)
                                .foregroundStyle(selected ? Color.primary : Color.secondary)
                                .padding(.horizontal, 10)
                                .background(selected ? Color.accentColor.opacity(0.08) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .overlay(alignment: .bottom) {
                                    if selected {
                                        Rectangle()
                                            .fill(Color.primary)
                                            .frame(height: 2)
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
                                    Label(component.name, systemImage: "folder")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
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
                    if drive.searchExpanded || !drive.filter.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(.secondary)
                            TextField("搜索当前目录", text: $drive.filter)
                                .textFieldStyle(.plain)
                                .frame(width: 138)
                                .focused($driveSearchFocused)
                                .onChange(of: driveSearchFocused) { focused in
                                    if !focused, drive.filter.isEmpty { drive.searchExpanded = false }
                                }
                        }
                        .downloadField(width: 176, height: 32)
                        .background {
                            SearchOutsideClickMonitor(
                                isExpanded: Binding(get: { drive.searchExpanded },
                                                    set: { drive.searchExpanded = $0 }),
                                filter: $drive.filter,
                                onOutside: {
                                    driveSearchFocused = false
                                    drive.searchExpanded = false
                                }
                            )
                        }
                    } else {
                        Button {
                            drive.searchExpanded = true
                            driveSearchFocused = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .regular))
                        }
                        .disabled(drive.accountID == nil || drive.loading)
                        .frame(width: 32, height: 32)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                    }
                    Button {
                        loadDriveDirectory(Array(drive.path.dropLast()))
                    } label: {
                        Label("上级", systemImage: "arrow.up")
                    }
                        .disabled(drive.path.count <= 1 || drive.loading)
                        .font(.system(size: 13))
                        .buttonStyle(DownloadSecondaryButtonStyle())
                    Button {
                        loadDriveDirectory(drive.path.isEmpty
                            ? [CloudShareDirectory(id: "0", name: "根目录")] : drive.path, resetFilter: false)
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .disabled(drive.loading)
                    .font(.system(size: 13))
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
                if drive.accountID == nil || drive.filteredEntries.isEmpty {
                    if drive.loading {
                        DownloadEmptyState(icon: "cloud",
                                           title: "正在加载",
                                           message: "正在读取网盘目录…")
                    } else if drive.accountID == nil {
                        DownloadEmptyState(icon: "person.crop.circle",
                                           title: "还没有账号",
                                           message: "登录网盘账号后即可浏览我的网盘")
                    } else if !drive.filter.isEmpty {
                        DownloadEmptyState(icon: "magnifyingglass",
                                           title: "没有匹配的文件",
                                           message: "请修改搜索内容或清空搜索")
                    } else if drive.entries.isEmpty {
                        DownloadEmptyState(icon: "folder",
                                           title: "此目录为空",
                                           message: "当前目录中没有可显示的文件或文件夹")
                    } else {
                        DownloadEmptyState(icon: "magnifyingglass",
                                           title: "没有匹配的文件",
                                           message: "请修改搜索内容或清空搜索")
                    }
                } else {
                    ShareFileTable(entries: drive.filteredEntries, selection: $drive.selection,
                                   directoryID: drive.path.last?.id, scrollTarget: nil, isLoading: drive.loading,
                                   open: { entry in
                                       loadDriveDirectory(drive.path + [CloudShareDirectory(id: entry.id, name: entry.name)])
                                   }, download: readOnly ? nil : { downloadDriveFiles($0) }, favorite: nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack(spacing: 8) {
                    if readOnly {
                        Text("百度网盘暂仅支持浏览")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !readOnly {
                        Button("下载选中") { downloadDriveFiles(drive.selection) }
                            .disabled(drive.accountID == nil || drive.selection.isEmpty || drive.loading)
                            .buttonStyle(DownloadPrimaryButtonStyle())
                        Button("下载全部") { downloadDriveFiles(nil) }
                            .disabled(drive.accountID == nil || drive.entries.isEmpty || drive.loading)
                            .buttonStyle(DownloadSecondaryButtonStyle())
                    }
                    Button(drive.fetchingLinks ? "获取中…" : "获取直链") { exportDriveDirectLinks(drive.selection) }
                        .disabled(readOnly || drive.accountID == nil || drive.selection.isEmpty || drive.loading)
                        .buttonStyle(DownloadSecondaryButtonStyle())
                }
                .padding(.top, 24)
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
        drive.fetchingLinks = false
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
                    drive.locations.remember(path, for: account.id)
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

    private func exportDriveDirectLinks(_ selection: Set<String>) {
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
            drive.fetchingLinks = true
            drive.error = nil
            drive.request = Task { @MainActor in
                do {
                    let files = try await collectShareFiles(entries, directoryID: directory.id) {
                        try await client.listDrive(directory: $0)
                    }
                    guard !files.isEmpty else { throw CloudError.requestFailed("选中的文件夹中没有可取链的文件。") }
                    let items = try await resolveDirectLinks(files, source: .drive, client: client, account: account)
                    guard !Task.isCancelled, drive.requestID == requestID, cloudAccounts.revision == revision else { return }
                    drive.loading = false
                    drive.fetchingLinks = false
                    sidebar.directLinks = DirectLinkResult(items: items, provider: account.cloud,
                                                          origin: .drive(accountID: account.id, provider: account.cloud))
                } catch {
                    guard !Task.isCancelled, drive.requestID == requestID, cloudAccounts.revision == revision else { return }
                    drive.loading = false
                    drive.fetchingLinks = false
                    drive.error = "无法获取直链：\(error.localizedDescription)"
                }
            }
        } catch {
            drive.error = "无法获取直链：\(error.localizedDescription)"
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

    private func exportShareDirectLinks(_ selection: Set<String>) {
        guard !share.shareLoading, let reference = share.shareReference, let token = share.shareToken,
              let directory = share.sharePath.last, let client = share.shareClient else {
            share.shareError = "分享不可用，请重新解析。"
            return
        }
        let account = share.shareAccountID.flatMap { id in
            cloudAccounts.accounts.first { $0.id == id && $0.cloud == reference.cloud }
        } ?? (share.shareAccountID == nil ? cloudAccounts.account(for: reference.cloud) : nil)
        guard let account else {
            share.shareError = cloudAccounts.error ?? "获取直链前请先在“账号”中登录\(reference.cloud.title)账号。"
            return
        }
        let entries = shareEntriesForDownload(share.shareEntries, selection: selection)
        guard !entries.isEmpty else {
            share.shareError = "请选择至少一个文件。"
            return
        }
        cancelShareRequest()
        let requestID = share.shareRequestID
        let accountRevision = cloudAccounts.revision
        share.shareLoading = true
        share.fetchingLinks = true
        share.shareError = nil
        share.shareNotice = nil
        share.shareRequest = Task { @MainActor in
            do {
                let downloadClient = try CloudProviders.service(account: account)
                let files = try await collectShareFiles(entries, directoryID: directory.id) {
                    try await client.list(share: reference, token: token, directory: $0)
                }
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                guard !files.isEmpty else {
                    share.shareLoading = false
                    share.fetchingLinks = false
                    share.shareError = "选中的文件夹中没有可导出直链的文件。"
                    return
                }
                let items = try await resolveDirectLinks(files, source: .share(reference),
                                                         client: downloadClient, account: account)
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                share.shareLoading = false
                share.fetchingLinks = false
                sidebar.directLinks = DirectLinkResult(items: items, provider: reference.cloud,
                                                      origin: .share(accountID: account.id, reference: reference))
            } catch {
                guard !Task.isCancelled, share.shareRequestID == requestID,
                      cloudAccounts.revision == accountRevision else { return }
                share.shareLoading = false
                share.fetchingLinks = false
                share.shareError = "无法获取直链：\(error.localizedDescription)"
            }
        }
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
        share.fetchingLinks = false
    }

    private func parseCopiedShare() {
        let pasteboard = NSPasteboard.general
        guard let found = share.clipboard.detect(
            changeCount: pasteboard.changeCount, enabled: clipboardAutoParse,
            text: { pasteboard.string(forType: .string) }),
              !manager.isPreparingToQuit, !share.fetchingLinks,
              found.reference.id != share.shareReference?.id else { return }
        sidebar.selection = .downloads
        sidebar.downloadTab = .share
        share.shareInput = found.text
        share.previousShareInput = found.text
        share.sharePasscode = found.reference.passcode
        parseShare()
    }

    private func parseShare(saved: CloudSavedShare? = nil) {
        cancelShareRequest()
        share.shareReference = nil
        share.shareToken = nil
        share.shareAccountID = nil
        share.shareClient = nil
        share.sharePath = [.root]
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
        case .about: return "关于"
        case .tasks: return "任务"
        case .downloads, .none: return "下载"
        }
    }

    private var settingsPage: some View {
        GeometryReader { geometry in
            settingsContent(minWidth: max(900, geometry.size.width))
        }
        .task(id: sidebar.selection) {
            if sidebar.selection == .settings { vlcStatus.detect() }
        }
    }

    private func settingsContent(minWidth: CGFloat) -> some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeading(title: "设置", subtitle: "设置自动保存；部分更改在新任务启动时生效")

                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 12) {
                        SurfaceCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("网络与下载", systemImage: "network")
                                    .font(.headline)

                                HStack(alignment: .center, spacing: 12) {
                                    Text("性能档位")
                                        .frame(width: 112, alignment: .leading)
                                    HStack(spacing: 4) {
                                        ForEach(DownloadPerformanceTier.allCases) { tier in
                                            Button(tier.title) {
                                                if tier == .overload && manager.performance.tier != .overload {
                                                    sidebar.dialog = AppDialog(
                                                        title: "启用超载模式",
                                                        message: "超载模式允许单文件最多 2048 路连接。高并发可能触发网盘限流、临时封禁或降低磁盘性能。",
                                                        confirmTitle: "启用",
                                                        cancelTitle: "取消",
                                                        destructive: true
                                                    ) {
                                                        manager.setPerformance(manager.performance.selecting(.overload))
                                                    }
                                                } else {
                                                    manager.setPerformance(manager.performance.selecting(tier))
                                                }
                                            }
                                            .buttonStyle(DownloadSegmentButtonStyle(
                                                selected: manager.performance.tier == tier,
                                                width: 62
                                            ))
                                        }
                                    }
                                    .padding(3)
                                    .background(Color(nsColor: .controlBackgroundColor),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color(nsColor: .separatorColor).opacity(0.5))
                                    }
                                    Button {
                                        sidebar.diskMediaDraft = manager.diskMedia
                                        sidebar.diskMediaSheet = true
                                    } label: {
                                        Image(systemName: "internaldrive")
                                            .font(.system(size: 15))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 34, height: 34)
                                    }
                                    .buttonStyle(.plain)
                                    .background(Color(nsColor: .controlBackgroundColor),
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color(nsColor: .separatorColor).opacity(0.5))
                                    }
                                    .help("手动指定磁盘类型")
                                }

                                HStack(alignment: .center, spacing: 12) {
                                    Text("并发设置")
                                        .frame(width: 112, alignment: .leading)
                                    HStack(spacing: 0) {
                                        Button {
                                            sidebar.threadDraft = manager.connectionLimit(for: nil)
                                            sidebar.threadSelection = ThreadSelection(provider: nil)
                                        } label: {
                                            Image(systemName: "arrow.down.circle")
                                                .frame(width: 24, height: 32)
                                        }
                                        .buttonStyle(.plain)
                                        ForEach(CloudProvider.allCases, id: \.self) { provider in
                                            Divider().frame(height: 18)
                                            Button {
                                                sidebar.threadDraft = manager.connectionLimit(for: provider)
                                                sidebar.threadSelection = ThreadSelection(provider: provider)
                                            } label: {
                                                providerIcon(provider)
                                                    .frame(width: 24, height: 32)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .background(Color(nsColor: .controlBackgroundColor),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color(nsColor: .separatorColor).opacity(0.5))
                                    }
                                }
                                HStack {
                                    Text("")
                                        .frame(width: 112)
                                    Text("每个下载任务独立使用所选连接数；多任务的总并发可能更高，可能触发限流或降低磁盘性能。设置对新启动或继续的任务生效。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                if let error = manager.performanceError {
                                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                                }
                            }
                        }

                        SurfaceCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("任务与网络", systemImage: "slider.horizontal.3")
                                    .font(.headline)

                                HStack(alignment: .center, spacing: 12) {
                                    Text("同时下载任务数")
                                        .frame(width: 112, alignment: .leading)
                                    Picker("同时下载任务数", selection: Binding(
                                        get: { manager.networkSettings.simultaneousTasks },
                                        set: { value in
                                            var settings = manager.networkSettings
                                            settings.simultaneousTasks = min(10, max(1, value))
                                            manager.setNetworkSettings(settings)
                                        })) {
                                        ForEach([1, 2, 3] + (manager.networkSettings.simultaneousTasks > 3
                                            ? [manager.networkSettings.simultaneousTasks] : []), id: \.self) { value in
                                            Text("\(value)").tag(value)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    .frame(width: 88, height: 34)
                                }

                                HStack(alignment: .center, spacing: 12) {
                                    Text("机械盘连接上限")
                                        .frame(width: 112, alignment: .leading)
                                    Picker("机械盘连接上限", selection: Binding(
                                        get: { manager.networkSettings.hddConnectionLimit },
                                        set: { value in
                                            var settings = manager.networkSettings
                                            settings.hddConnectionLimit = value
                                            manager.setNetworkSettings(settings)
                                        })) {
                                        let choices = [8, 16, 32, 64, 96, 128, 192, 256, 512, 1024]
                                        ForEach((choices + (choices.contains(manager.networkSettings.hddConnectionLimit)
                                            ? [] : [manager.networkSettings.hddConnectionLimit])).sorted(), id: \.self) { value in
                                            Text("\(value)").tag(value)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    .frame(width: 120, height: 34)
                                    .help("同一机械盘同时运行一个下载任务；设置变更从下次启动任务时生效。")
                                }

                                HStack(alignment: .center, spacing: 12) {
                                    Text("全局限速")
                                        .frame(width: 112, alignment: .leading)
                                    Picker("全局限速", selection: Binding(
                                        get: { manager.networkSettings.maxTotalSpeedBytesPerSecond },
                                        set: { value in
                                            var settings = manager.networkSettings
                                            settings.maxTotalSpeedBytesPerSecond = value
                                            manager.setNetworkSettings(settings)
                                        })) {
                                        Text("不限速").tag(Int64(0))
                                        Text("1 MB/s").tag(Int64(1024 * 1024))
                                        Text("2 MB/s").tag(Int64(2 * 1024 * 1024))
                                        Text("5 MB/s").tag(Int64(5 * 1024 * 1024))
                                        Text("10 MB/s").tag(Int64(10 * 1024 * 1024))
                                        Text("20 MB/s").tag(Int64(20 * 1024 * 1024))
                                        Text("50 MB/s").tag(Int64(50 * 1024 * 1024))
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    .frame(width: 180, height: 34)
                                }
                                Text("同一机械盘同时运行一个任务，连接上限在任务启动时生效。全局限速对普通下载、网盘下载和分片下载生效。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack(alignment: .center, spacing: 12) {
                                    Text("代理")
                                        .frame(width: 112, alignment: .leading)
                                    Toggle("跟随 macOS 系统代理", isOn: Binding(
                                        get: { manager.networkSettings.followSystemProxy },
                                        set: { value in
                                            var settings = manager.networkSettings
                                            settings.followSystemProxy = value
                                            manager.setNetworkSettings(settings)
                                        }))
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                }
                                Text("影响新建的下载及网盘 API 会话；已有会话保持不变。登录页面和百度网盘网页使用系统代理。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack(alignment: .center, spacing: 12) {
                                    Text("换链加速")
                                        .frame(width: 112, alignment: .leading)
                                    Toggle("链接池换链加速", isOn: Binding(
                                        get: { manager.networkSettings.linkPoolEnabled && manager.networkSettings.linkPoolConfirmed },
                                        set: { enabled in
                                            if enabled {
                                                let alert = NSAlert()
                                                alert.alertStyle = .warning
                                                alert.messageText = "开启链接池换链加速？"
                                                alert.informativeText = "开启后，大文件会额外请求下载直链，可能触发网盘限速或临时封禁。只有能确认同一文件版本的链接才会用于分流和低速换链；其他情况保持单链。"
                                                alert.addButton(withTitle: "开启")
                                                alert.addButton(withTitle: "取消")
                                                guard alert.runModal() == .alertFirstButtonReturn else { return }
                                            }
                                            var settings = manager.networkSettings
                                            settings.linkPoolEnabled = enabled
                                            settings.linkPoolConfirmed = enabled
                                            manager.setNetworkSettings(settings)
                                        }))
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                }
                                HStack(alignment: .top, spacing: 12) {
                                    Color.clear.frame(width: 112, height: 1)
                                    Text("仅对可确认同一文件版本的网盘大文件生效；设置从下次启动任务生效。现有失效或 412 备用取链不受影响。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }

                        playerSettingsCard
                    }
                    .frame(maxWidth: .infinity)

                    VStack(alignment: .leading, spacing: 12) {
                        storageSettingsCard

                        SurfaceCard {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("通用", systemImage: "macwindow")
                                    .font(.headline)
                                HStack(spacing: 12) {
                                    Text("关闭窗口")
                                        .frame(width: 70, alignment: .leading)
                                    Picker("关闭窗口", selection: $closeAction) {
                                        ForEach(CloseAction.allCases) { action in
                                            Text(action.title).tag(action)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.segmented)
                                    .fixedSize()
                                }
                                Toggle("复制网盘分享链接后自动解析", isOn: $clipboardAutoParse)
                                    .toggleStyle(.checkbox)
                                Text("开启后会读取新复制的剪贴板文字；系统可能要求允许访问剪贴板。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        SurfaceCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("外观", systemImage: "paintpalette")
                                    .font(.headline)
                                HStack(spacing: 12) {
                                    Text("主题")
                                        .frame(width: 70, alignment: .leading)
                                    Picker("主题", selection: $appearance) {
                                        ForEach([AppAppearance.light, .dark, .system]) { option in
                                            Text(option.title).tag(option)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.segmented)
                                    .fixedSize()
                                }
                                Text(appearance.hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(alignment: .top, spacing: 12) {
                                    Text("配色预览")
                                        .frame(width: 70, alignment: .leading)
                                    AppearanceColorPreview()
                                }
                            }
                        }

                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(24)
            .frame(minWidth: minWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }

    private var storageSettingsCard: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 14) {
                Label("存储", systemImage: "externaldrive")
                    .font(.headline)

                HStack(alignment: .center, spacing: 8) {
                    Text("磁盘缓存")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    Picker("磁盘缓存", selection: Binding(
                        get: { manager.downloadStorageSettings.bufferMegabytes },
                        set: { value in
                            var settings = manager.downloadStorageSettings
                            settings.bufferMegabytes = value
                            manager.setDownloadStorageSettings(settings)
                        })) {
                        Text("自动").tag(0)
                        ForEach([64, 128, 256, 512], id: \.self) { value in
                            Text("\(value)").tag(value)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Text("MB").font(.caption).foregroundStyle(.secondary)
                }
                Text("共写分片的总内存预算，按同时下载任务数分配；自动为 128 MB。单连接和独立分片不使用此缓存。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .top, spacing: 10) {
                    Text("下载目录").frame(width: 70, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(manager.directory.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                                .padding(.horizontal, 7)
                                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                            Button("更改") { manager.chooseDirectory() }
                                .buttonStyle(DownloadSecondaryButtonStyle(height: 28))
                            Button("打开") { manager.openDirectory() }
                                .buttonStyle(DownloadSecondaryButtonStyle(height: 28))
                        }
                        Text("更改目录后新任务使用新目录")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    Text("转存清理").frame(width: 70, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("下载完成后自动清理云盘转存文件", isOn: Binding(
                            get: { manager.downloadStorageSettings.autoClean },
                            set: { value in
                                var settings = manager.downloadStorageSettings
                                settings.autoClean = value
                                manager.setDownloadStorageSettings(settings)
                            }))
                        .toggleStyle(.checkbox)
                        Text("关闭后完成的任务保留转存副本；已开始的清理不会中断。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    Text("严格校验").frame(width: 70, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("下载完成后全量校验", isOn: Binding(
                            get: { manager.downloadStorageSettings.strictVerify },
                            set: { value in
                                var settings = manager.downloadStorageSettings
                                settings.strictVerify = value
                                manager.setDownloadStorageSettings(settings)
                            }))
                            .toggleStyle(.checkbox)
                        Text("使用可信来源哈希校验整个文件；来源哈希缺失或不可靠时会降级，并提示未完成哈希校验。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let error = manager.downloadStorageSettingsError {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
        }
    }

    private var playerSettingsCard: some View {
        SurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("播放器", systemImage: "play.rectangle")
                        .font(.headline)
                    Spacer()
                    Text(vlcStatus.ready ? "已就绪" : "未检测到")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(vlcStatus.ready ? Color.green : Color.secondary)
                }
                Text(vlcStatus.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("下载中的视频可直接播放已下载部分，无需等下载完成")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("重新检测") { vlcStatus.detect() }
                        .buttonStyle(DownloadSecondaryButtonStyle(height: 26))
                    Button("打开下载页") {
                        NSWorkspace.shared.open(URL(string: "https://www.videolan.org/vlc/")!)
                    }
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 26))
                }
            }
        }
    }

    private var accountsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                PageHeading(title: "账号", subtitle: "登录后可浏览「我的网盘」、转存分享文件；不登录也能用直链下载")

                if let error = cloudAccounts.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                SurfaceCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("网盘账号", systemImage: "person.crop.circle")
                                .font(.headline)
                            Spacer()
                            Button("导出 Cookie") { exportCloudCookies() }
                                .buttonStyle(DownloadSecondaryButtonStyle(height: 26))
                        }
                        Text("九家可同时登录。登录失败可以重试，或点「登录账号」换一种方式。凭证只保存在本机，不外传。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: [
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12)
                        ], alignment: .leading, spacing: 10) {
                            ForEach(CloudProvider.allCases, id: \.self) { provider in
                                providerAccountCard(provider)
                            }
                        }
                    }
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
        let account = cloudAccounts.account(for: provider)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 8) {
                providerIcon(provider)
                    .frame(width: 20, height: 20)
                Text(provider.title.hasSuffix("网盘") ? provider.title : "\(provider.title)网盘")
                    .font(.callout.weight(.semibold))
                Spacer()
                Text(account == nil ? "未登录" : "已登录")
                    .font(.caption)
                    .foregroundStyle(account == nil ? Color.secondary : Color.green)
            }
            Text(providerHint(provider))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(height: 24, alignment: .topLeading)
                .lineLimit(2)
            if let account {
                Text(account.name)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ProviderAccountCapacityView(provider: provider, account: account)
            HStack(spacing: 6) {
                Button("账号列表") {
                    sidebar.accountManager = ProviderAccountSelection(provider: provider)
                }
                .frame(maxWidth: .infinity)
                .disabled(providerAccounts.isEmpty)
                .buttonStyle(DownloadSecondaryButtonStyle(height: 24))
                if [.quark, .xunlei, .pan115].contains(provider) {
                    Button("登录账号") {
                        sidebar.loginOptions = ProviderAccountSelection(provider: provider)
                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 24))
                } else {
                    Button("登录账号") {
                        cloudAccounts.loginMethod = .web(provider)
                        cloudAccounts.showingLogin = true
                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 24))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor).opacity(0.4))
        }
    }

    private func providerHint(_ provider: CloudProvider) -> String {
        switch provider {
        case .quark: return "扫码或内嵌登录"
        case .uc: return "内嵌登录或网页登录"
        case .aliyun: return "内嵌登录"
        case .xunlei: return "网页登录（可用短信验证）"
        case .baidu: return "网页登录"
        case .mobile: return "内嵌登录"
        case .pikpak: return "网页登录"
        case .tianyi: return "内嵌登录"
        case .pan115: return "网页登录或手动输入 Cookie"
        }
    }

    private func loginOptionsSheet(_ provider: CloudProvider) -> some View {
        let content = VStack(alignment: .leading, spacing: 14) {
            HStack {
                providerIcon(provider)
                    .frame(width: 20, height: 20)
                Text("登录\(provider.title)")
                    .font(.headline)
                Spacer()
            }
            if provider == .quark {
                Button("夸克 App 扫码登录") {
                    cloudAccounts.loginMethod = .qr
                    sidebar.loginOptions = nil
                    cloudAccounts.showingLogin = true
                }
                .frame(maxWidth: .infinity)
                .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
            }
            if provider == .pan115 {
                Button("手动输入 Cookie") {
                    cloudAccounts.loginMethod = .pan115Cookie
                    sidebar.loginOptions = nil
                    cloudAccounts.showingLogin = true
                }
                .frame(maxWidth: .infinity)
                .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
            }
            Button(provider == .xunlei ? "网页登录（可使用短信）" : "网页登录") {
                cloudAccounts.loginMethod = .web(provider)
                sidebar.loginOptions = nil
                cloudAccounts.showingLogin = true
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
        }
        let panel = content.padding(20)
        return panel.frame(width: 360)
    }

    private func threadSelectionSheet(_ selection: ThreadSelection) -> some View {
        let defaults: [Int]
        if selection.provider == .xunlei {
            defaults = [6, 8, 16, 32, 64, 128, 256, 512, 1024, 2048]
                .filter { $0 <= manager.performance.tier.ceiling }
        } else if selection.provider == .pan115 {
            defaults = [8, 16, 32, 64, 128, 256, 512, 1024, 2048]
                .filter { $0 <= manager.performance.tier.ceiling }
        } else {
            defaults = [16, 32, 64, 128, 256, 512, 1024, 2048]
                .filter { $0 <= manager.performance.tier.ceiling }
        }
        let current = manager.connectionLimit(for: selection.provider)
        let presets = Array(Set(defaults + [current])).sorted()
        let content = VStack(alignment: .leading, spacing: 14) {
            HStack {
                if let provider = selection.provider {
                    providerIcon(provider).frame(width: 20, height: 20)
                } else {
                    Image(systemName: "arrow.down.circle").frame(width: 20, height: 20)
                }
                Text("\(selection.title)并发连接数")
                    .font(.headline)
                Spacer()
                Button {
                    sidebar.threadSelection = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 12) {
                Text("并发数")
                Spacer()
                Text("\(sidebar.threadDraft) 路")
                    .font(.headline.monospacedDigit())
                    .frame(width: 90, alignment: .trailing)
            }
            ThreadPresetWheel(
                presets: presets,
                selection: sidebar.threadDraft,
                onSelect: { sidebar.threadDraft = $0 }
            )
            Text("并非线程越多越快，大多数情况下使用默认即可")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("最多可设置 \(manager.performance.tier.ceiling) 路；实际并发受网盘限制。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = manager.performanceError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { sidebar.threadSelection = nil }
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
                Button("确定") {
                    manager.setConnectionLimit(sidebar.threadDraft, for: selection.provider)
                    if manager.performanceError == nil { sidebar.threadSelection = nil }
                }
                    .buttonStyle(DownloadPrimaryButtonStyle(height: 32, minWidth: 76))
            }
        }
        let panel = content.padding(20)
        return panel.frame(width: 390)
    }

    private var diskMediaSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("磁盘类型")
                    .font(.headline)
                Spacer()
                Button {
                    sidebar.diskMediaSheet = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }

            Picker("磁盘类型", selection: Binding(
                get: { sidebar.diskMediaDraft },
                set: { sidebar.diskMediaDraft = $0 }
            )) {
                ForEach(DiskMediaMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            .padding(.vertical, 4)

            Text(sidebar.diskMediaDraft == .auto
                 ? "软件会读取目标磁盘类型，用于下载任务调度及共写批量写入。"
                 : "手动选择后，新启动的下载任务将按此磁盘类型调度，共写任务也会使用对应的批量写入方式。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = manager.performanceError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { sidebar.diskMediaSheet = false }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(DownloadSecondaryButtonStyle(height: 32))
                Button("确定") {
                    if sidebar.diskMediaDraft != .auto && sidebar.diskMediaDraft != manager.diskMedia {
                        sidebar.confirmDiskMedia = true
                    } else {
                        applyDiskMedia()
                    }
                }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(DownloadPrimaryButtonStyle(height: 32, minWidth: 76))
            }
        }
        .padding(20)
        .frame(width: 390)
        .alert("确认手动指定磁盘类型？", isPresented: $sidebar.confirmDiskMedia) {
            Button("取消", role: .cancel) {}
            Button("确认") { applyDiskMedia() }
        } message: {
            Text("选择错误的磁盘类型可能导致写入性能下降。设置只影响新建的共写下载任务。")
        }
    }

    private func applyDiskMedia() {
        manager.setDiskMedia(sidebar.diskMediaDraft)
        if manager.performanceError == nil { sidebar.diskMediaSheet = false }
    }

    private func accountManagerSheet(_ provider: CloudProvider) -> some View {
        let providerAccounts = cloudAccounts.accounts.filter { $0.cloud == provider }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                providerIcon(provider)
                    .frame(width: 20, height: 20)
                Text("\(provider.title)账号")
                    .font(.headline)
                Spacer()
            }
            if providerAccounts.isEmpty {
                Text("暂无已登录账号")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                List {
                    ForEach(providerAccounts) { account in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(account.name)
                                    .font(.callout.weight(.medium))
                                Text(account.id)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if cloudAccounts.account(for: provider)?.id == account.id {
                                Label("当前", systemImage: "checkmark")
                                    .foregroundStyle(.green)
                                    .font(.caption)
                            }
                            Button("选择") {
                                selectAccount(account.id)
                            }
                            .disabled(cloudAccounts.account(for: provider)?.id == account.id)
                            Button("移除", role: .destructive) {
                                do { try cloudAccounts.remove(account.id) }
                                catch { cloudAccounts.error = error.localizedDescription }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .frame(height: min(CGFloat(providerAccounts.count * 58 + 16), 280))
                .listStyle(.plain)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.35),
                            in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Spacer()
                Button("关闭") { sidebar.accountManager = nil }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 430)
    }

    private func exportCloudCookies() {
        let panel = NSSavePanel()
        panel.nameFieldLabel = "导出文件"
        panel.nameFieldStringValue = "Kiki-Cookies.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let payload = cloudAccounts.accounts.map { account in
            [
                "provider": account.cloud.rawValue,
                "name": account.name,
                "accountID": account.id,
                "cookies": account.cookies.map { cookie in
                    [
                        "name": cookie.name,
                        "value": cookie.value,
                        "domain": cookie.domain,
                        "path": cookie.path
                    ]
                }
            ] as [String: Any]
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            sidebar.showToast("Cookie 已导出")
        } catch {
            cloudAccounts.error = "导出 Cookie 失败：\(error.localizedDescription)"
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
                .frame(width: 16, height: 16)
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

@MainActor
private struct ProviderAccountCapacityView: View {
    let provider: CloudProvider
    let account: CloudAccount?
    @StateObject private var capacity = CloudCapacityModel()

    var body: some View {
        if let account {
            HStack(spacing: 4) {
                Image(systemName: "externaldrive")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if capacity.loading {
                    Text("容量读取中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let value = capacity.capacity {
                    Text(provider == .baidu ? value.estimatedDescription : value.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("容量暂不可用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: account.id) {
                await capacity.load(account: account)
            }
        }
    }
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

private struct DownloadSegmentButtonStyle: ButtonStyle {
    let selected: Bool
    let width: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(selected ? .semibold : .regular))
            .frame(width: width, height: 28)
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .background(
                selected ? Color(nsColor: .textBackgroundColor) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(selected ? Color(nsColor: .separatorColor).opacity(0.65) : Color.clear)
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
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
                Text(item.status == .finishing && item.verificationPending == true ? "正在校验" : item.status.label)
                    .font(.caption.weight(.medium))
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
                case .queued, .downloading:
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
                case .finishing:
                    if item.verificationPending == true {
                        Button("暂停") { manager.pause(item.id) }
                        Button("取消") { manager.cancel(item.id) }
                    }
                case .pausing, .cancelling:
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
                Text(item.cloudShare?.cleanupAutomatically == false
                     || (!manager.downloadStorageSettings.autoClean && !manager.isCleaningCopy(item.id))
                     ? "自动清理已关闭，网盘副本已保留，可手动清理。"
                     : "正在清理或等待清理网盘副本，任务记录暂不能清除。")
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
        case .queued, .paused, .waitingRetry: return .orange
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
