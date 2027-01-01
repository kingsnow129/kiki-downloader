import Foundation
import WebKit

@MainActor
enum CloudWebSessions {
    private static var temporaryBaiduStores: [UUID: WKWebsiteDataStore] = [:]

    static func temporaryBaiduStore(_ id: UUID) -> WKWebsiteDataStore {
        if let store = temporaryBaiduStores[id] { return store }
        let store = WKWebsiteDataStore.nonPersistent()
        temporaryBaiduStores[id] = store
        return store
    }

    private static func pendingKey(_ provider: CloudProvider) -> String {
        "\(provider.rawValue)WebSessionsPendingRemoval"
    }

    private static func pending(_ provider: CloudProvider) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: pendingKey(provider)) ?? [])
    }

    static func scheduleRemoval(_ id: UUID, provider: CloudProvider) {
        var ids = pending(provider)
        ids.insert(id.uuidString)
        UserDefaults.standard.set(Array(ids), forKey: pendingKey(provider))
    }

    static func keep(_ id: UUID, provider: CloudProvider) {
        var ids = pending(provider)
        ids.remove(id.uuidString)
        UserDefaults.standard.set(Array(ids), forKey: pendingKey(provider))
    }

    static func cleanupPending(accounts: CloudAccounts, provider: CloudProvider) {
        for value in pending(provider) {
            guard let id = UUID(uuidString: value) else {
                accounts.error = "无法清理\(provider.title)网页登录会话：保存的会话标识无效。"
                continue
            }
            cleanupLater(id, accounts: accounts, provider: provider)
        }
    }

    @available(macOS 14.0, *)
    static func removePersistentStore(_ id: UUID) async throws {
        // WebKit's removal callback needs its main run loop initialized first.
        _ = WKWebsiteDataStore.default()
        try await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    static func cleanupLater(_ id: UUID, accounts: CloudAccounts, provider: CloudProvider) {
        Task { @MainActor [weak accounts] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) }
            catch { return }
            guard let accounts, pending(provider).contains(id.uuidString),
                  !accounts.accounts.contains(where: {
                      $0.aliyunCredential?.webSessionID == id || $0.xunleiCredential?.webSessionID == id ||
                      $0.baiduWebSessionID == id
                  }) else { return }
            do {
                if #available(macOS 14.0, *) {
                    try await removePersistentStore(id)
                } else if provider == .baidu {
                    temporaryBaiduStores[id] = nil
                } else {
                    return
                }
                keep(id, provider: provider)
            } catch {
                accounts.error = "无法清理旧的\(provider.title)网页登录会话，重启应用后会再次尝试：\(error.localizedDescription)"
            }
        }
    }
}
