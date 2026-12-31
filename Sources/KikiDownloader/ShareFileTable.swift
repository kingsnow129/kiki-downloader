import AppKit
import SwiftUI

struct ShareSelectAllCheckbox: NSViewRepresentable {
    let state: NSControl.StateValue
    let isEnabled: Bool
    let toggle: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "全选当前显示", target: context.coordinator,
                              action: #selector(Coordinator.clicked))
        button.allowsMixedState = true
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.toggle = toggle
        button.state = state
        button.isEnabled = isEnabled
    }

    final class Coordinator: NSObject {
        var toggle: (() -> Void)?

        @objc func clicked() { toggle?() }
    }
}

struct ShareFileTable: NSViewRepresentable {
    let entries: [CloudFileEntry]
    @Binding var selection: Set<String>
    let directoryID: String?
    let scrollTarget: String?
    let isLoading: Bool
    let open: (CloudFileEntry) -> Void
    let download: ((Set<String>) -> Void)?
    let favorite: ((Set<String>) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = ShareFileTableView()
        table.frame = scroll.contentView.bounds
        table.autoresizingMask = [.width]
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 30
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file")))
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.openRow = { [weak coordinator = context.coordinator] row in coordinator?.open(row) ?? false }
        table.menuForRow = { [weak coordinator = context.coordinator] row in coordinator?.menu(row) }
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? ShareFileTableView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self
        table.interactionEnabled = !isLoading
        let rows = entries.map { RowKey(id: $0.id, name: $0.name, size: $0.size, isDirectory: $0.isDirectory) }
        let directoryChanged = coordinator.directoryID != directoryID
        coordinator.updating = true
        if coordinator.rows != rows || directoryChanged {
            coordinator.rows = rows
            coordinator.directoryID = directoryID
            table.selectionAnchor = nil
            table.reloadData()
        }
        let indexes = IndexSet(entries.indices.filter { selection.contains(entries[$0].id) })
        if table.selectedRowIndexes != indexes {
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
        coordinator.updateCheckboxes(table)
        coordinator.updating = false
        if directoryChanged {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            coordinator.scrollTarget = nil
        }
        if coordinator.scrollTarget != scrollTarget {
            coordinator.scrollTarget = scrollTarget
            if let scrollTarget {
                DispatchQueue.main.async { [weak table, weak coordinator] in
                    guard let table, let coordinator, coordinator.scrollTarget == scrollTarget,
                          let index = coordinator.parent.entries.firstIndex(where: { $0.id == scrollTarget })
                    else { return }
                    table.scrollRowToVisible(index)
                }
            }
        }
    }

    fileprivate struct RowKey: Equatable {
        let id: String
        let name: String
        let size: Int64?
        let isDirectory: Bool
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: ShareFileTable
        fileprivate var rows: [RowKey] = []
        var directoryID: String?
        var scrollTarget: String?
        var updating = false

        init(_ parent: ShareFileTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard parent.entries.indices.contains(row) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("share-file")
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? ShareFileCell
                ?? ShareFileCell()
            cell.identifier = identifier
            cell.configure(parent.entries[row], selected: tableView.isRowSelected(row))
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            let ids = table.selectedRowIndexes.compactMap { row in
                parent.entries.indices.contains(row) ? parent.entries[row].id : nil
            }
            parent.selection = Set(ids)
            updateCheckboxes(table)
        }

        func updateCheckboxes(_ table: NSTableView) {
            let range = table.rows(in: table.visibleRect)
            guard range.location != NSNotFound else { return }
            for row in range.location..<(range.location + range.length) {
                (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ShareFileCell)?
                    .setSelected(table.isRowSelected(row))
            }
        }

        @discardableResult
        func open(_ row: Int) -> Bool {
            guard !parent.isLoading, parent.entries.indices.contains(row) else { return false }
            let entry = parent.entries[row]
            guard entry.isDirectory else { return false }
            parent.open(entry)
            return true
        }

        func menu(_ row: Int) -> NSMenu? {
            guard !parent.isLoading, parent.entries.indices.contains(row) else { return nil }
            let entry = parent.entries[row]
            let ids = parent.selection.contains(entry.id) ? parent.selection : [entry.id]
            let menu = NSMenu()
            if ids.count == 1, entry.isDirectory {
                let item = NSMenuItem(title: "打开文件夹", action: #selector(openMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = row
                menu.addItem(item)
            }
            if parent.download != nil {
                let download = NSMenuItem(title: "下载文件", action: #selector(downloadMenuItem(_:)), keyEquivalent: "")
                download.target = self
                download.representedObject = Array(ids)
                menu.addItem(download)
            }
            if parent.favorite != nil {
                let favorite = NSMenuItem(title: "收藏文件", action: #selector(favoriteMenuItem(_:)), keyEquivalent: "")
                favorite.target = self
                favorite.representedObject = Array(ids)
                favorite.isEnabled = ids.count == 1
                menu.addItem(favorite)
            }
            return menu
        }

        @objc private func openMenuItem(_ sender: NSMenuItem) {
            if let row = sender.representedObject as? Int { open(row) }
        }

        @objc private func downloadMenuItem(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String] { parent.download?(Set(ids)) }
        }

        @objc private func favoriteMenuItem(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String] { parent.favorite?(Set(ids)) }
        }
    }
}

final class ShareFileTableView: NSTableView {
    var interactionEnabled = true
    var selectionAnchor: Int?
    var openRow: ((Int) -> Bool)?
    var menuForRow: ((Int) -> NSMenu?)?

    override func mouseDown(with event: NSEvent) {
        guard interactionEnabled else { return }
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return }
        window?.makeFirstResponder(self)
        if event.clickCount >= 2, openRow?(row) == true {
            return
        }
        if event.modifierFlags.contains(.shift), let anchor = selectionAnchor,
           anchor >= 0, anchor < numberOfRows {
            let range = min(anchor, row)..<(max(anchor, row) + 1)
            var indexes = selectedRowIndexes
            indexes.insert(integersIn: range)
            selectRowIndexes(indexes, byExtendingSelection: false)
        } else {
            selectionAnchor = row
            if isRowSelected(row) {
                deselectRow(row)
            } else {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: true)
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if interactionEnabled { super.keyDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard interactionEnabled else { return nil }
        let row = row(at: convert(event.locationInWindow, from: nil))
        return row >= 0 ? menuForRow?(row) : nil
    }
}

private final class ShareFileCell: NSTableCellView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        name.lineBreakMode = .byTruncatingTail
        size.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        size.textColor = .secondaryLabelColor
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = NSStackView(views: [checkbox, icon, name, size])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            checkbox.widthAnchor.constraint(equalToConstant: 18)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(_ entry: CloudFileEntry, selected: Bool) {
        let iconName: String
        let iconColor: NSColor
        if entry.isDirectory {
            iconName = "folder.fill"
            iconColor = .systemOrange
        } else {
            switch entry.name.lowercased().split(separator: ".").last.map(String.init) {
            case "mp4", "mov", "mkv", "avi", "wmv", "flv", "m4v", "webm", "ts":
                iconName = "play.rectangle.fill"
                iconColor = .systemBlue
            case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg":
                iconName = "photo.fill"
                iconColor = .systemGreen
            case "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus":
                iconName = "waveform"
                iconColor = .systemPurple
            case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "cab":
                iconName = "archivebox.fill"
                iconColor = .systemYellow
            case "pdf":
                iconName = "doc.richtext.fill"
                iconColor = .systemRed
            case "txt", "md", "rtf", "log", "csv":
                iconName = "doc.text.fill"
                iconColor = .secondaryLabelColor
            case "doc", "docx", "pages":
                iconName = "doc.fill"
                iconColor = .systemBlue
            case "xls", "xlsx", "numbers", "ods":
                iconName = "tablecells.fill"
                iconColor = .systemGreen
            case "ppt", "pptx", "key", "odp":
                iconName = "rectangle.split.3x1.fill"
                iconColor = .systemOrange
            case "dmg", "iso", "pkg", "exe", "msi", "apk":
                iconName = "shippingbox.fill"
                iconColor = .systemGray
            default:
                iconName = "doc.fill"
                iconColor = .secondaryLabelColor
            }
        }
        icon.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)
        icon.contentTintColor = iconColor
        name.stringValue = entry.name
        size.stringValue = entry.isDirectory ? "" :
            entry.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
        setSelected(selected)
    }

    func setSelected(_ selected: Bool) { checkbox.state = selected ? .on : .off }
}
