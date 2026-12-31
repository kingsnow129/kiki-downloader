import AppKit
import SwiftUI
import Testing
@testable import KikiDownloader

private struct EmptyAppearanceAccountStorage: CloudAccountStorage {
    func read() throws -> Data? { nil }
    func write(_ data: Data) throws {}
}

struct AppDelegateTests {
    @Test @MainActor
    func appearancePreviewUsesLiveSystemColors() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 164, height: 55),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AppearanceColorPreview().fixedSize())
        window.contentView = view
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            view.appearance = appearance
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
            for (index, color) in [NSColor.windowBackgroundColor, .controlBackgroundColor,
                                   .labelColor, .secondaryLabelColor].enumerated() {
                var resolved: NSColor?
                appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.deviceRGB) }
                let expected = try #require(resolved)
                let actual = try #require(bitmap.colorAt(x: Int(CGFloat(16 + 44 * index) * scale),
                                                        y: Int(16 * scale))?.usingColorSpace(.deviceRGB))
                #expect(abs(actual.redComponent - expected.redComponent) < 0.08,
                        "\(name.rawValue), \(index): \(actual) versus \(expected)")
                #expect(abs(actual.greenComponent - expected.greenComponent) < 0.08)
                #expect(abs(actual.blueComponent - expected.blueComponent) < 0.08)
                #expect(abs(actual.alphaComponent - expected.alphaComponent) < 0.08)
            }
        }
    }

    @Test @MainActor
    func reopensOnlyWhenNoWindowIsVisible() {
        let delegate = AppDelegate()
        var reopened = 0
        delegate.openMainWindow = { reopened += 1 }

        #expect(delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: true))
        #expect(reopened == 0)
        #expect(!delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        #expect(reopened == 1)
    }

    @Test @MainActor
    func appearanceChangesAndReturnsToSystem() async throws {
        let app = NSApplication.shared
        let originalAppearance = app.appearance
        defer { app.appearance = originalAppearance }
        let suiteName = "local.kiki.downloader.appearance-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("dark", forKey: "appearance")
        app.appearance = NSAppearance(named: .aqua)

        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let manager = DownloadManager(stateDirectory: state)
        let accounts = CloudAccounts(storage: EmptyAppearanceAccountStorage())
        let content = MainWindow(manager: manager, cloudAccounts: accounts,
                                 shareLibrary: CloudShareLibrary(directory: state), appDelegate: AppDelegate())
            .defaultAppStorage(defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: content)
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        for expected in [AppAppearance.dark, .light, .system] {
            defaults.set(expected.rawValue, forKey: "appearance")
            for _ in 0..<30 {
                let name = app.appearance?.name
                if (expected == .system && name == nil)
                    || (expected == .light && name == .aqua)
                    || (expected == .dark && name == .darkAqua) {
                    break
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            switch expected {
            case .system: #expect(app.appearance == nil)
            case .light: #expect(app.appearance?.name == .aqua)
            case .dark: #expect(app.appearance?.name == .darkAqua)
            }
            let names: [NSAppearance.Name] = [.aqua, .darkAqua]
            #expect(window.effectiveAppearance.bestMatch(from: names)
                    == app.effectiveAppearance.bestMatch(from: names))
        }
    }
}
