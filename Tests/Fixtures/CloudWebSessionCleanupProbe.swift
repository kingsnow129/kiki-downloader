import AppKit
import CoreFoundation
import Foundation

enum CloudProvider: String {
    case aliyun, baidu
    var title: String { rawValue }
}

struct CloudCredential {
    let webSessionID: UUID?
}

struct CloudAccount {
    var aliyunCredential: CloudCredential?
    var xunleiCredential: CloudCredential?
    var baiduWebSessionID: UUID?
}

@MainActor
final class CloudAccounts {
    var accounts: [CloudAccount] = []
    var error: String?
}

@main
struct CloudWebSessionCleanupProbe {
    @MainActor
    static func main() async {
        guard #available(macOS 14, *) else { exit(77) }
        _ = NSApplication.shared
        do {
            try await CloudWebSessions.removePersistentStore(UUID())
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
        guard CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication) else {
            print("无法同步测试进程的偏好设置。")
            exit(1)
        }
    }
}
