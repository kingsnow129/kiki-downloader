import Foundation

struct UCProvider: CommonCloudProviderDefinition {
    let kind = CloudProvider.uc
    let title = "UC"
    let domain = "uc.cn"
    let webHost = "drive.uc.cn"
    let apiHost = "pc-api.uc.cn"
    let product = "UCBrowser"
    let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 "
        + "Electron/18.3.5.4-b478491100 Safari/537.36 Channel/ucpan_other_ch"
    let shareListPath = "share/sharepage/v2/detail"
    let shareListUsesPost = true
    let downloadQuery = ["sys": "win32", "ve": "1.8.8"]
    let csrfCookieName: String? = "ctoken"

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try CommonCloudDriveService(account: account, configuration: configuration, provider: self)
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        try await UCLoginClient(session: session).verifyWebLogin(cookies: cookies)
    }
}
