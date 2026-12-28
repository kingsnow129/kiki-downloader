import Foundation

struct AliyunProvider: CloudProviderDefinition {
    let kind = CloudProvider.aliyun
    let title = "阿里云盘"
    let domain = "alipan.com"
    let webHost = "www.alipan.com"
    let apiHost = "api.aliyundrive.com"
    let product = "web"
    let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    func shareID(from url: URL) -> String? { AliyunShareURL.id(from: url) }
    func shareURL(id: String) -> String { "https://www.alipan.com/s/\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try AliyunDriveService(account: account, configuration: configuration)
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await AliyunDriveService(account: account, configuration: configuration).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        throw CloudError.requestFailed("请在阿里云盘登录网页中验证账号。")
    }
}

private struct AliyunTransferState: Codable {
    let id: String
    let pending: Bool
    let sourceID: String
    let directoryID: String
}

struct AliyunDriveService: CloudDriveService {
    private let share: AliyunShareClient
    private let drive: AliyunTransferClient
    private let driveID: String

    init(account: CloudAccount, configuration: URLSessionConfiguration) throws {
        guard account.cloud == .aliyun, let credential = account.aliyunCredential,
              !credential.userID.isEmpty, account.id == "aliyun:" + credential.userID,
              !credential.accessToken.isEmpty, !credential.defaultDriveID.isEmpty,
              !credential.deviceID.isEmpty else {
            throw CloudError.requestFailed("阿里云盘账号凭证不可用，请重新登录原账号。")
        }
        let login = AliyunLoginResult(userID: credential.userID, name: account.name,
                                      accessToken: credential.accessToken, defaultDriveID: credential.defaultDriveID,
                                      resourceDriveID: credential.resourceDriveID, domainID: credential.domainID)
        driveID = credential.resourceDriveID ?? credential.defaultDriveID
        share = AliyunShareClient(configuration: configuration)
        drive = try AliyunTransferClient(account: login, deviceID: credential.deviceID,
                                         privateKey: credential.devicePrivateKey, configuration: configuration)
    }

    func capacity() async throws -> CloudCapacity { try await drive.capacity() }

    func token(for reference: CloudShareReference) async throws -> String {
        guard reference.cloud == .aliyun else { throw CloudError.invalidResponse }
        return try await share.token(shareID: reference.id, passcode: reference.passcode)
    }

    func list(share reference: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard reference.cloud == .aliyun else { throw CloudError.invalidResponse }
        return try await share.list(shareID: reference.id, token: token, directory: directory)
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        try await drive.listDrive(directory: directory)
    }

    func source(share reference: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let token = try await token(for: reference)
        let entries = try await list(share: reference, token: token, directory: directory)
        guard entries.contains(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("分享文件已不存在或无法访问，请重新解析分享。")
        }
        return CloudShareSource(shareID: reference.id, fileID: fileID, shareToken: token,
                                fileToken: "", directoryID: directory)
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        throw CloudError.requestFailed("阿里分享文件使用转存下载。")
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        try await drive.createTemporaryDirectory(name: name)
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        let result = try await drive.submit(shareID: source.shareID, shareToken: source.shareToken,
                                            fileID: source.fileID, driveID: driveID, directoryID: directoryID)
        let state: AliyunTransferState
        switch result {
        case .copied(let id):
            state = AliyunTransferState(id: id, pending: false, sourceID: source.fileID, directoryID: directoryID)
        case .pending(let id):
            state = AliyunTransferState(id: id, pending: true, sourceID: source.fileID, directoryID: directoryID)
        }
        return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }

    func transferResult(taskID: String) async throws -> String {
        guard let data = taskID.data(using: .utf8) else { throw CloudError.invalidResponse }
        let state = try JSONDecoder().decode(AliyunTransferState.self, from: data)
        guard !state.id.isEmpty, !state.sourceID.isEmpty, !state.directoryID.isEmpty else {
            throw CloudError.invalidResponse
        }
        if !state.pending {
            guard state.id != state.sourceID, state.id != state.directoryID,
                  state.id != "root", state.id != "0" else { throw CloudError.invalidResponse }
            return state.id
        }
        for attempt in 0..<80 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: 500_000_000) }
            switch try await drive.result(taskID: state.id, sourceID: state.sourceID, directoryID: state.directoryID) {
            case .copied(let id): return id
            case .pending: continue
            }
        }
        throw CloudError.requestFailed("阿里转存任务尚未完成，请稍后重试。")
    }

    func storedLink(fileID: String) async throws -> URL { try await drive.storedLink(fileID: fileID) }
    func alternateStoredLink(fileID: String) async throws -> URL { try await drive.storedLink(fileID: fileID) }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        throw CloudError.requestFailed("阿里云盘登录状态不可用，请重新登录原账号。")
    }

    func deleteCopy(fileID: String) async throws {
        throw CloudError.requestFailed("缺少转存来源信息，未执行清理。")
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard let directoryID else { throw CloudError.requestFailed("缺少临时目录信息，未执行清理。") }
        try await drive.deleteCopy(fileID: fileID, sourceID: sourceID, directoryID: directoryID)
    }
}
