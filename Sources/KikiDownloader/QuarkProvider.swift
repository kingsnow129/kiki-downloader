import Foundation

struct QuarkProvider: CommonCloudProviderDefinition {
    let kind = CloudProvider.quark
    let title = "夸克"
    let domain = "quark.cn"
    let webHost = "pan.quark.cn"
    let apiHost = "drive-pc.quark.cn"
    let product = "ucpro"
    let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 "
        + "Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"
    let shareListPath = "share/sharepage/detail"
    let shareListUsesPost = false
    let downloadQuery: [String: String] = [:]
    let csrfCookieName: String? = nil

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try CommonCloudDriveService(account: account, configuration: configuration, provider: self)
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        try await QuarkLoginClient(session: session).verifyWebLogin(cookies: cookies)
    }
}
