import AppKit
import SwiftUI

@MainActor
func confirmTaskRemoval(_ ids: Set<UUID>, manager: DownloadManager) {
    manager.removeStoppedTasks(ids) { prompt in
        let copies = prompt.copies
        let uncertain = prompt.uncertain
        let hasCopies = copies > 0 || uncertain > 0
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "移除 \(prompt.count) 条任务记录？"
        var details: [String] = []
        if prompt.failed > 0 {
            details.append("移除时会删除 \(prompt.failed) 条失败任务的本地未完成文件和下载进度，不影响已下载完成的文件。")
        }
        if hasCopies { details.append("「保留副本」不会删除任何网盘文件。") }
        if copies > 0 {
            details.append("「删除副本」会用任务绑定的账号删除 \(copies) 个转存副本。删除失败的记录会保留。")
        }
        if uncertain > 0 {
            details.append("有 \(uncertain) 条任务无法确认副本，请先检查网盘临时目录。"
                           + (copies > 0 ? "选择「删除副本」时将跳过并保留这些记录。" : ""))
        }
        if prompt.inspect { details.append("上次清理结果不确定，请先检查网盘回收站和临时目录。") }
        alert.informativeText = details.joined(separator: "\n\n")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: hasCopies ? "保留副本" : "删除并移除").hasDestructiveAction = true
        if copies > 0 { alert.addButton(withTitle: "删除副本").hasDestructiveAction = true }
        switch alert.runModal() {
        case .alertSecondButtonReturn: return .keep
        case .alertThirdButtonReturn: return .delete
        default: return .cancel
        }
    }
}

enum DownloadTaskFilter: String, CaseIterable {
    case all = "全部", active = "进行中", failed = "失败 / 已取消", completed = "已完成"

    func matches(_ status: DownloadStatus) -> Bool {
        switch status {
        case .completed: return self == .all || self == .completed
        case .failed, .cancelled: return self == .all || self == .failed
        case .queued, .downloading, .waitingRetry, .pausing, .paused, .cancelling, .finishing:
            return self == .all || self == .active
        }
    }
}

struct DownloadSpeedSamples {
    private var previous: [UUID: Int64] = [:]
    private var lastTime: TimeInterval?
    private(set) var rates: [UUID: Int64] = [:]

    mutating func sample(_ items: [DownloadItem], at time: TimeInterval) {
        let elapsed = time - (lastTime ?? time)
        var current: [UUID: Int64] = [:]
        rates.removeAll(keepingCapacity: true)
        for item in items where item.status == .downloading {
            current[item.id] = item.received
            if let old = previous[item.id], old >= 0, item.received >= old, elapsed > 0 {
                rates[item.id] = Int64(exactly: (Double(item.received - old) / elapsed).rounded(.down))
            }
        }
        previous = current
        lastTime = time
    }
}

private struct TaskFolder: Hashable {
    let provider: String
    let source: String
    let directory: URL

    init(_ item: DownloadItem) {
        provider = item.isCloudTask ? item.cloud.title : "直链下载"
        source = item.cloudShare != nil ? "分享下载" : item.cloudDrive != nil ? "我的网盘" : "直链"
        directory = item.directory
    }
}

private struct PlaybackSelection: Identifiable {
    let id: UUID
}

private struct TaskSpeedSparkline: View {
    let values: [Int64]

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let maxValue = max(values.max() ?? 1, 1)
            let points = values.enumerated().map { index, value in
                let x = values.count <= 1
                    ? size.width
                    : CGFloat(index) * size.width / CGFloat(max(values.count - 1, 1))
                let y = size.height - CGFloat(value) / CGFloat(maxValue) * size.height
                return CGPoint(x: x, y: y)
            }
            guard points.count > 1 else { return }
            var path = Path()
            path.move(to: points[0])
            for point in points.dropFirst() { path.addLine(to: point) }
            context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
        }
    }
}

@MainActor
private final class DownloadTasksState: ObservableObject {
    @Published var filter = DownloadTaskFilter.all
    @Published var selection: Set<UUID> = []
    @Published var collapsedProviders: Set<String> = []
    @Published var collapsedFolders: Set<TaskFolder> = []
    @Published var speeds = DownloadSpeedSamples()
    @Published var speedHistory: [Int64] = []
    @Published var openError: String?
    @Published var playback: PlaybackSelection?
}

struct DownloadTasksView: View {
    @ObservedObject var manager: DownloadManager
    @StateObject private var state = DownloadTasksState()

    var body: some View {
        let visible = manager.items.filter { state.filter.matches($0.status) }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                PageHeading(title: "任务", subtitle: "右键任务行可单独暂停 / 恢复 / 取消 / 删除并移除")
                HStack {
                    Text("文件需下载部分才可播放")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                HStack {
                    ForEach(DownloadTaskFilter.allCases, id: \.self) { tab in
                        Button {
                            state.filter = tab
                            state.selection.removeAll()
                        } label: {
                            HStack(spacing: 5) {
                                Text(tab.rawValue)
                                Text("\(manager.items.filter { tab.matches($0.status) }.count)")
                                    .font(.caption.monospacedDigit())
                            }
                            .padding(.horizontal, 6).padding(.vertical, 7)
                            .foregroundStyle(state.filter == tab ? Color.accentColor : Color.secondary)
                            .overlay(alignment: .bottom) {
                                if state.filter == tab { Capsule().fill(Color.accentColor).frame(height: 2) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    Text("共 \(visible.count) 条")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    let pendingCount = manager.items.filter { $0.status == .paused || $0.status == .cancelled || $0.status == .failed }.count
                    if pendingCount > 0 {
                        Button {
                            state.filter = .active
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down.circle")
                                    .font(.caption)
                                Text("未完成")
                                    .font(.caption.weight(.semibold))
                                Text("\(pendingCount)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor, in: Capsule())
                            }
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                toolbar
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            if visible.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(Color.accentColor.opacity(0.65))
                    Text(manager.items.isEmpty ? "还没有任务" : "此分类暂无任务")
                        .font(.callout.weight(.semibold))
                    if manager.items.isEmpty {
                        Text("在「下载」页添加文件后，任务会出现在这里。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button("查看全部任务") { state.filter = .all }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                taskList(visible)
            }
            bottomStatusBar
        }
        .task(id: manager.items.contains { $0.status == .downloading }) {
            state.speeds = DownloadSpeedSamples()
            while !Task.isCancelled && manager.items.contains(where: { $0.status == .downloading }) {
                state.speeds.sample(manager.items, at: ProcessInfo.processInfo.systemUptime)
                let speed = state.speeds.rates.values.reduce(Int64(0), +)
                state.speedHistory.append(speed)
                if state.speedHistory.count > 60 { state.speedHistory.removeFirst(state.speedHistory.count - 60) }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .alert("无法打开", isPresented: Binding(get: { state.openError != nil }, set: { if !$0 { state.openError = nil } })) {
            Button("好") { state.openError = nil }
        } message: { Text(state.openError ?? "") }
        .sheet(item: $state.playback) { selection in
            DownloadPlaybackView(manager: manager, id: selection.id)
        }
    }

    private var bottomStatusBar: some View {
        let active = manager.items.filter {
            $0.status == .downloading || $0.status == .waitingRetry
        }
        let speed = active.reduce(Int64(0)) { $0 + (state.speeds.rates[$1.id] ?? 0) }
        let downloaded = manager.items.reduce(Int64(0)) { $0 + max(0, $1.received) }
        let total = manager.items.reduce(Int64(0)) { $0 + max(0, $1.expected) }
        let progress = total > 0 ? Double(downloaded) / Double(total) : 0
        let percent = total > 0 ? progress * 100 : 0

        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Circle()
                    .fill(active.isEmpty ? Color.secondary : Color.green)
                    .frame(width: 8, height: 8)
                Text(active.isEmpty ? "空闲" : "正在下载 \(active.count) 个任务")
                    .font(.caption.weight(.semibold))
                Divider().frame(height: 16)
                Text(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .frame(minWidth: 86)
                Divider().frame(height: 16)
                Text(total > 0
                     ? "\(ByteCountFormatter.string(fromByteCount: downloaded, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
                     : "—")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                ProgressView(value: progress)
                    .frame(maxWidth: .infinity)
                    .tint(.accentColor)
                Text(percent.formatted(.number.precision(.fractionLength(1))) + "%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .frame(width: 44)
                Divider().frame(height: 16)
                TaskSpeedSparkline(values: state.speedHistory)
                    .frame(width: 160, height: 28)
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var toolbar: some View {
        let running = manager.items.filter { $0.status == .queued || $0.status == .downloading || $0.status == .waitingRetry }
        let paused = manager.items.filter { $0.status == .paused }
        return HStack {
            Button {
                if running.isEmpty {
                    for item in paused { manager.resume(item.id) }
                } else {
                    for item in running { manager.pause(item.id) }
                }
            } label: {
                Label(running.isEmpty && !paused.isEmpty ? "全部继续" : "全部暂停",
                      systemImage: running.isEmpty && !paused.isEmpty ? "play.fill" : "pause.fill")
            }
            .disabled(running.isEmpty && paused.isEmpty)
            .help("作用于所有分类，不限于当前选中的任务。")
            Button {
                manager.clearCompleted()
            } label: {
                Label("清空已完成", systemImage: "trash")
            }
                .disabled(!manager.canClearCompleted)
                .help("只移除无需清理网盘副本的已完成记录，不删除文件。")
            Spacer()
            Button { open(manager.directory) } label: {
                Label("打开下载目录", systemImage: "folder")
            }
            .help(manager.directory.path)
        }
    }

    private func expanded<Key: Hashable>(_ key: Key, in collapsed: Binding<Set<Key>>) -> Binding<Bool> {
        Binding(get: { !collapsed.wrappedValue.contains(key) }, set: { expanded in
            if expanded { collapsed.wrappedValue.remove(key) }
            else { collapsed.wrappedValue.insert(key) }
        })
    }

    private func taskList(_ visible: [DownloadItem]) -> some View {
        let groups = Dictionary(grouping: visible, by: TaskFolder.init)
        let providers = Dictionary(grouping: groups.keys, by: \.provider)
        return List {
            ForEach(providers.keys.sorted(), id: \.self) { provider in
                let folders = (providers[provider] ?? []).sorted {
                    ($0.source, $0.directory.path) < ($1.source, $1.directory.path)
                }
                DisclosureGroup(isExpanded: expanded(provider, in: $state.collapsedProviders)) {
                    ForEach(folders, id: \.self) { folder in
                        let items = groups[folder] ?? []
                        DisclosureGroup(isExpanded: expanded(folder, in: $state.collapsedFolders)) {
                            ForEach(items) { item in
                                DownloadRow(item: item, selected: state.selection.contains(item.id),
                                            manager: manager, speed: state.speeds.rates[item.id]) {
                                    open(item.destination)
                                }
                                .onTapGesture {
                                    selectTask(item.id, visible: visible)
                                }
                                .contextMenu {
                                    let ids = state.selection.contains(item.id) ? state.selection : [item.id]
                                    actions(for: visible.filter { ids.contains($0.id) })
                                }
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                                .listRowSeparator(.hidden)
                            }
                        } label: {
                            Text("\(folder.source) · \(folder.directory.lastPathComponent) · \(items.count) 个文件")
                                .font(.callout).foregroundStyle(.secondary).help(folder.directory.path)
                        }
                    }
                } label: {
                    HStack {
                        Label(provider, systemImage: provider == "直链下载" ? "link" : "icloud")
                            .font(.headline)
                        Text("\(folders.reduce(0) { $0 + (groups[$1]?.count ?? 0) })")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                }
            }
        }
        .listStyle(.plain)
        .listRowBackground(Color.clear)
        .scrollContentBackground(.hidden)
    }

    private func selectTask(_ id: UUID, visible: [DownloadItem]) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.command) {
            if state.selection.contains(id) {
                state.selection.remove(id)
            } else {
                state.selection.insert(id)
            }
        } else if modifiers.contains(.shift) {
            let anchor = state.selection.first ?? id
            let visibleIDs = visible.map(\.id)
            guard let anchorIndex = visibleIDs.firstIndex(of: anchor),
                  let targetIndex = visibleIDs.firstIndex(of: id) else {
                state.selection.insert(id)
                return
            }
            let range = min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)
            state.selection.formUnion(range.map { visibleIDs[$0] })
        } else {
            state.selection = [id]
        }
    }

    @ViewBuilder
    private func actions(for items: [DownloadItem]) -> some View {
        let running = items.filter { $0.status == .queued || $0.status == .downloading || $0.status == .waitingRetry }
        let paused = items.filter { $0.status == .paused }
        let resumable = paused + items.filter(\.canResumeFailed)
        let retryable = items.filter { ($0.status == .failed || $0.status == .cancelled) && !manager.isCleaningCopy($0.id) }
        if !running.isEmpty {
            Button("暂停（\(running.count)）") { for item in running { manager.pause(item.id) } }
        }
        if !resumable.isEmpty {
            Button("继续（\(resumable.count)）") { for item in resumable { manager.resume(item.id) } }
        }
        if !retryable.isEmpty {
            Button("重新下载（\(retryable.count)）") { for item in retryable { manager.retry(item.id) } }
        }
        if !running.isEmpty || !paused.isEmpty {
            Button("取消下载（\(running.count + paused.count)）", role: .destructive) {
                for item in running + paused { manager.cancel(item.id) }
            }
        }
        if !retryable.isEmpty {
            Button("删除并移除（\(retryable.count)）", role: .destructive) {
                confirmTaskRemoval(Set(retryable.map(\.id)), manager: manager)
            }
        }
        if items.count == 1, let item = items.first {
            if DownloadPlaybackRanges.canPlay(item) {
                Button("边下边播") { state.playback = PlaybackSelection(id: item.id) }
            }
            if item.status == .completed {
                Button("打开文件") { open(item.destination) }
                Button("在 Finder 中定位") { manager.reveal(item.id) }
            }
        }
    }

    private func open(_ url: URL?) {
        guard let url, url.isFileURL, FileManager.default.fileExists(atPath: url.path),
              NSWorkspace.shared.open(url) else {
            state.openError = "文件或目录不存在，或系统无法打开。请检查保存位置。"
            return
        }
    }
}
