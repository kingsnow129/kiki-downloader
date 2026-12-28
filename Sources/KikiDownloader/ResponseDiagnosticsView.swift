import AppKit
import SwiftUI

private enum FullResponseAction {
    case copy, export
}

@MainActor
private final class ResponseDiagnosticsViewState: ObservableObject {
    @Published var selectedID: UUID?
    @Published var error: String?
    @Published var query = ""
    @Published var kind = ResponseDiagnosticKindFilter.all
    @Published var status = ResponseDiagnosticStatusFilter.all
    @Published var reviewDraft = ""
    @Published var reviewing = false
}

struct ResponseDiagnosticsView: View {
    @ObservedObject private var log = ResponseDiagnostics.shared
    @StateObject private var state = ResponseDiagnosticsViewState()

    private var filteredEntries: [ResponseDiagnostic] {
        let filter = ResponseDiagnosticFilter(query: state.query, kind: state.kind, status: state.status)
        return log.entries.filter(filter.matches).reversed()
    }

    private var selected: ResponseDiagnostic? { filteredEntries.first { $0.id == state.selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("日志").font(.title2.bold())
                Spacer()
                Button("清空全部") { confirmClear() }
                    .disabled(log.entries.isEmpty)
            }
            Text("仅保存在本次运行的内存中，不会自动上传；完整内容可能包含凭证和个人信息。")
                .font(.callout).foregroundStyle(.secondary)
            Text("记录网盘 API 响应、下载响应头及百度网页读取摘要，不记录网页正文或下载文件内容。最多保留 200 条、16 MiB 响应体；超限会丢弃旧记录。")
                .font(.caption).foregroundStyle(.secondary)
            if log.discardedCount > 0 {
                Text("因容量限制已丢弃 \(log.discardedCount) 条旧记录。")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                TextField("搜索域名、路径、方法或状态码", text: $state.query)
                    .textFieldStyle(.roundedBorder)
                Picker("类型", selection: $state.kind) {
                    ForEach(ResponseDiagnosticKindFilter.allCases, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 115)
                Picker("状态", selection: $state.status) {
                    ForEach(ResponseDiagnosticStatusFilter.allCases, id: \.self) { status in
                        Text(status.rawValue).tag(status)
                    }
                }
                .labelsHidden()
                .frame(width: 145)
            }
            Text("显示 \(filteredEntries.count) / \(log.entries.count) 条；搜索不包含链接参数或响应体。")
                .font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                List(selection: $state.selectedID) {
                    ForEach(filteredEntries) { entry in
                        VStack(alignment: .leading) {
                            Text(entry.title).lineLimit(1)
                            Text(entry.path).font(.caption).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            HStack {
                                Text(entry.baiduPage != nil ? "网盘网页" : (entry.isDownload ? "文件下载" : "网盘 API"))
                                Text(entry.date, style: .time)
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(entry.id)
                    }
                }
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)
                VStack(alignment: .leading) {
                    if let selected {
                        HStack {
                            Button("复制脱敏") { copy(selected.text(redacted: true)) }
                                .buttonStyle(.borderedProminent)
                            Button("导出脱敏") { export(selected.text(redacted: true)) }
                            Menu("完整内容") {
                                Button("复制完整响应") { confirmFull(.copy, entry: selected) }
                                Button("导出完整响应") { confirmFull(.export, entry: selected) }
                            }
                        }
                        if selected.baiduPage == nil, !selected.isDownload, let status = selected.status, (400...599).contains(status) {
                            Button("检查错误详情…") {
                                guard let draft = selected.errorReviewDraft else {
                                    state.error = "没有可提取的 JSON 错误文本。"
                                    return
                                }
                                state.reviewDraft = draft
                                state.reviewing = true
                            }
                        }
                        Text("下方显示完整响应；分享时请使用「复制脱敏」。")
                            .font(.caption).foregroundStyle(.secondary)
                        ScrollView([.vertical, .horizontal]) {
                            Text(selected.text(redacted: false))
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        Text(filteredEntries.isEmpty && !log.entries.isEmpty
                             ? "没有符合筛选条件的响应。" : "选择一条响应以查看详情。")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(20)
        .sheet(isPresented: $state.reviewing, onDismiss: { state.reviewDraft = "" }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("检查错误详情").font(.headline)
                Text("末尾附有服务器错误原文，仅遮盖部分敏感内容。请先删除账号、文件名、链接、凭证等信息，再复制。")
                    .foregroundStyle(.orange)
                TextEditor(text: $state.reviewDraft)
                    .font(.system(.body, design: .monospaced))
                HStack {
                    Spacer()
                    Button("取消") { state.reviewing = false }.keyboardShortcut(.cancelAction)
                    Button("已检查，复制") {
                        copy(state.reviewDraft)
                        state.reviewing = false
                    }
                    .disabled(state.reviewDraft.isEmpty)
                }
            }
            .padding(20)
            .frame(width: 630, height: 470)
        }
        .onChange(of: state.query) { _ in clearHiddenSelection() }
        .onChange(of: state.kind) { _ in clearHiddenSelection() }
        .onChange(of: state.status) { _ in clearHiddenSelection() }
        .alert("操作失败", isPresented: Binding(
            get: { state.error != nil }, set: { if !$0 { state.error = nil } }
        )) {
            Button("好") { state.error = nil }
        } message: {
            Text(state.error ?? "")
        }
    }

    private func clearHiddenSelection() {
        if selected == nil { state.selectedID = nil }
    }

    private func confirmClear() {
        let alert = NSAlert()
        alert.messageText = "清空全部日志？"
        alert.informativeText = "这会清除所有日志，包括当前筛选条件下未显示的记录。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空全部")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        log.clear()
        state.selectedID = nil
    }

    private func confirmFull(_ action: FullResponseAction, entry: ResponseDiagnostic) {
        let alert = NSAlert()
        alert.messageText = "完整响应可能包含敏感信息"
        alert.informativeText = "可能包含令牌、Cookie、下载地址和个人文件信息。请确认接收方可信，并在分享前检查内容。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        switch action {
        case .copy: copy(entry.text(redacted: false))
        case .export: export(entry.text(redacted: false))
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.setString(text, forType: .string) {
            state.error = "无法复制到剪贴板。"
        }
    }

    private func export(_ text: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "kiki-response.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try exportResponseDiagnostic(text, to: url)
        } catch {
            state.error = "无法导出日志：\(error.localizedDescription)"
        }
    }
}
