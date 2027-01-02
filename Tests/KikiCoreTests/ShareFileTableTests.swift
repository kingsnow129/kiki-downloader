import AppKit
import SwiftUI
import Testing
@testable import KikiDownloader

private final class ShareTableDataSource: NSObject, NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { 4 }
}

@MainActor
private final class ShareTableSelection: ObservableObject {
    @Published var value: Set<String> = []
}

private struct ShareTableHarness: View {
    let entries: [CloudFileEntry]
    @ObservedObject var selection: ShareTableSelection
    let open: (CloudFileEntry) -> Void
    var scrollTarget: String?

    var body: some View {
        ShareFileTable(entries: entries, selection: $selection.value, directoryID: "0", scrollTarget: scrollTarget,
                       isLoading: false, open: open, download: { _ in }, favorite: { _ in })
    }
}

private struct ShareSelectAllHarness: View {
    @ObservedObject var selection: ShareTableSelection
    let visible: Set<String>

    var body: some View {
        let selected = visible.intersection(selection.value)
        let state: NSControl.StateValue = selected.isEmpty ? .off : (selected == visible ? .on : .mixed)
        ShareSelectAllCheckbox(state: state, isEnabled: !visible.isEmpty) {
            selection.value = toggleVisibleShareSelection(selection.value, visible: visible)
        }
    }
}

private func shareTableIn(_ view: NSView) -> ShareFileTableView? {
    if let table = view as? ShareFileTableView { return table }
    return view.subviews.lazy.compactMap { shareTableIn($0) }.first
}

@Suite
@MainActor
struct ShareFileTableTests {
    @Test
    func driveLocationsAreScopedAndRemovedWithAccounts() {
        var locations = CloudDriveLocations()
        let first = [CloudShareDirectory.root, CloudShareDirectory(id: "one", name: "One")]
        let second = [CloudShareDirectory.root, CloudShareDirectory(id: "two", name: "Two")]
        locations.remember(first, for: "account-a")
        locations.remember(second, for: "account-b")
        #expect(locations.path(for: "account-a") == first)
        #expect(locations.path(for: "account-b") == second)
        #expect(locations.path(for: "unknown") == [.root])
        locations.retain(accountIDs: ["account-b"])
        #expect(locations.path(for: "account-a") == [.root])
        #expect(locations.path(for: "account-b") == second)
    }

    @Test
    func selectAllCheckboxShowsMixedStateAndTogglesVisibleItems() async throws {
        _ = NSApplication.shared
        let selection = ShareTableSelection()
        let host = NSHostingView(rootView: ShareSelectAllHarness(selection: selection, visible: ["one", "two"]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func buttonIn(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton { return button }
            return view.subviews.lazy.compactMap { buttonIn($0) }.first
        }
        let button = try #require(buttonIn(host))
        func waitForState(_ expected: NSControl.StateValue) async throws {
            for _ in 0..<200 {
                if button.state == expected { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            Issue.record("Checkbox did not update to \(expected.rawValue)")
        }

        #expect(button.state == .off)
        button.performClick(nil)
        #expect(selection.value == ["one", "two"])
        try await waitForState(.on)
        selection.value = ["one"]
        try await waitForState(.mixed)
        button.performClick(nil)
        #expect(selection.value == ["one", "two"])
        try await waitForState(.on)
        button.performClick(nil)
        #expect(selection.value.isEmpty)
        try await waitForState(.off)
    }

    @Test
    func hostedTableLaysOutAndRoutesRowClicks() async throws {
        _ = NSApplication.shared
        let entries = try JSONDecoder().decode([CloudFileEntry].self, from: Data(
            #"[{"fid":"folder","file_name":"Folder","dir":true},{"fid":"file","file_name":"file.txt","dir":false}]"#.utf8
        ))
        let selection = ShareTableSelection()
        var opened: [String] = []
        let host = NSHostingView(rootView: ShareTableHarness(entries: entries, selection: selection,
                                                             open: { opened.append($0.id) }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)
        host.layoutSubtreeIfNeeded()

        let table = try #require(shareTableIn(host))
        #expect(table.bounds.width > 0)
        #expect(table.numberOfRows == 2)

        func checkboxIn(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton { return button }
            return view.subviews.lazy.compactMap { checkboxIn($0) }.first
        }
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let checkbox = try #require(checkboxIn(cell))
        #expect(checkbox.state == .off)

        func click(_ row: Int, x: CGFloat, count: Int) throws {
            let point = table.convert(NSPoint(x: x, y: table.rect(ofRow: row).midY), to: nil)
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: count,
                clickCount: count, pressure: 1
            ))
            let parent = try #require(table.superview)
            let hit = try #require(table.hitTest(parent.convert(point, from: nil)))
            hit.mouseDown(with: event)
        }
        try click(0, x: 10, count: 1)
        #expect(selection.value == ["folder"])
        #expect(checkbox.state == .on)
        try click(1, x: 80, count: 1)
        #expect(selection.value == ["folder", "file"])
        try click(1, x: 80, count: 1)
        #expect(selection.value == ["folder"])
        try click(1, x: 80, count: 1)
        try click(0, x: 80, count: 2)
        #expect(opened == ["folder"])
        try click(1, x: 80, count: 2)
        #expect(selection.value == ["folder"])
    }

    @Test
    func favoriteTargetIsScrolledIntoView() async throws {
        _ = NSApplication.shared
        let json = (0..<60).map { #"{"fid":"f\#($0)","file_name":"file\#($0)","dir":false}"# }
            .joined(separator: ",")
        let entries = try JSONDecoder().decode([CloudFileEntry].self, from: Data("[\(json)]".utf8))
        let selection = ShareTableSelection()
        selection.value = ["f50"]
        let host = NSHostingView(rootView: ShareTableHarness(entries: entries, selection: selection,
                                                             open: { _ in }, scrollTarget: "f50"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)
        host.layoutSubtreeIfNeeded()
        let table = try #require(shareTableIn(host))
        #expect(table.isRowSelected(50))
        #expect(NSLocationInRange(50, table.rows(in: table.visibleRect)))
    }

    @Test
    func clicksToggleSelectionShiftExtendsAndDoubleClickOpensClickedRow() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let source = ShareTableDataSource()
        let table = ShareFileTableView(frame: NSRect(x: 0, y: 0, width: 400, height: 150))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file")))
        table.rowHeight = 30
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.dataSource = source
        window.contentView?.addSubview(table)
        table.reloadData()
        var opened: [Int] = []
        table.openRow = { opened.append($0); return true }

        func click(_ row: Int, count: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
            let point = table.convert(NSPoint(x: 10, y: table.rect(ofRow: row).midY), to: nil)
            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                clickCount: count, pressure: 1
            ))
            table.mouseDown(with: event)
        }

        try click(0)
        #expect(table.selectedRowIndexes == IndexSet(integer: 0))
        try click(2)
        #expect(table.selectedRowIndexes == IndexSet([0, 2]))
        try click(0)
        #expect(table.selectedRowIndexes == IndexSet(integer: 2))
        try click(3, flags: .shift)
        #expect(table.selectedRowIndexes == IndexSet(integersIn: 0..<4))
        try click(1, count: 2)
        #expect(opened == [1])
        #expect(table.selectedRowIndexes == IndexSet(integersIn: 0..<4))
        table.interactionEnabled = false
        try click(0)
        try click(0, count: 2)
        #expect(table.selectedRowIndexes == IndexSet(integersIn: 0..<4))
        #expect(opened == [1])
        _ = source
    }

    @Test
    func contextMenuTargetsSelectionOrClickedRow() throws {
        let entries = try JSONDecoder().decode([CloudFileEntry].self, from: Data(
            #"[{"fid":"folder","file_name":"Folder","dir":true},{"fid":"file","file_name":"file.txt","dir":false}]"#.utf8
        ))
        var downloaded: Set<String> = []
        var opened: [String] = []
        let view = ShareFileTable(entries: entries, selection: .constant(["folder"]), directoryID: "0",
                                  scrollTarget: nil, isLoading: false, open: { opened.append($0.id) },
                                  download: { downloaded = $0 }, favorite: { _ in })
        let coordinator = view.makeCoordinator()
        let folderMenu = try #require(coordinator.menu(0))
        let open = try #require(folderMenu.item(withTitle: "打开文件夹"))
        _ = NSApplication.shared.sendAction(try #require(open.action), to: open.target, from: open)
        #expect(opened == ["folder"])

        let fileMenu = try #require(coordinator.menu(1))
        #expect(fileMenu.item(withTitle: "打开文件夹") == nil)
        let download = try #require(fileMenu.item(withTitle: "下载文件"))
        _ = NSApplication.shared.sendAction(try #require(download.action), to: download.target, from: download)
        #expect(downloaded == ["file"])

        let multiple = ShareFileTable(entries: entries, selection: .constant(["folder", "file"]),
                                      directoryID: "0", scrollTarget: nil, isLoading: false,
                                      open: { _ in }, download: { downloaded = $0 }, favorite: { _ in })
        let multipleCoordinator = multiple.makeCoordinator()
        let multipleMenu = try #require(multipleCoordinator.menu(1))
        let multipleDownload = try #require(multipleMenu.item(withTitle: "下载文件"))
        _ = NSApplication.shared.sendAction(try #require(multipleDownload.action), to: multipleDownload.target,
                                            from: multipleDownload)
        #expect(downloaded == ["folder", "file"])
        #expect(multipleMenu.item(withTitle: "收藏文件")?.isEnabled == false)
        let drive = ShareFileTable(entries: entries, selection: .constant([]), directoryID: "0",
                                   scrollTarget: nil, isLoading: false, open: { _ in },
                                   download: { _ in }, favorite: nil)
        let driveMenu = try #require(drive.makeCoordinator().menu(1))
        #expect(driveMenu.item(withTitle: "下载文件") != nil)
        #expect(driveMenu.item(withTitle: "收藏文件") == nil)
    }
}
