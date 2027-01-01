import Foundation

struct CloudDriveLocations {
    private var paths: [String: [CloudShareDirectory]] = [:]

    func path(for accountID: String?) -> [CloudShareDirectory] {
        accountID.flatMap { paths[$0] } ?? [.root]
    }

    mutating func remember(_ path: [CloudShareDirectory], for accountID: String) {
        paths[accountID] = path
    }

    mutating func retain(accountIDs: Set<String>) {
        paths = paths.filter { accountIDs.contains($0.key) }
    }
}

struct CloudShareReference: Codable {
    let id: String
    let passcode: String
    let provider: CloudProvider?
    var cloud: CloudProvider { provider ?? .quark }
    var url: String { cloud.definition.shareURL(id: id) }

    init(input: String, passcode: String) throws {
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(input.startIndex..., in: input)
        guard let url = detector.firstMatch(in: input, range: range)?.url,
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil,
              let (cloud, id) = CloudProviders.parseShare(url) else {
            throw CloudError.requestFailed("请输入有效的网盘分享链接。")
        }
        self.id = id
        let enteredPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        if cloud == .baidu {
            let passwords = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "pwd" } ?? []
            guard !enteredPasscode.isEmpty || passwords.count <= 1 else {
                throw CloudError.requestFailed("链接包含多个提取码，请手动填写。")
            }
            var code = enteredPasscode.isEmpty ? passwords.first?.value ?? "" : enteredPasscode
            if code.isEmpty, let match = input.range(of: #"提取码\s*[:：]?\s*[a-zA-Z0-9]{4}(?![a-zA-Z0-9])"#, options: .regularExpression) {
                code = String(input[match].suffix(4))
            }
            guard code.isEmpty || code.range(of: #"^[a-zA-Z0-9]{4}\z"#, options: .regularExpression) != nil else {
                throw CloudError.requestFailed("百度网盘提取码应为 4 位字母或数字。")
            }
            self.passcode = code
        } else if enteredPasscode.isEmpty {
            var values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .filter { $0.name == (cloud == .pikpak ? "pass_code"
                    : (cloud == .tianyi ? "accessCode" : (cloud == .pan115 ? "password" : "pwd"))) }
                .compactMap(\.value) ?? []
            if cloud == .pan115, let fragment = url.fragment, fragment.hasPrefix("/") {
                let fragmentValues = URLComponents(string: "https://115.com" + fragment)?.queryItems?
                    .filter { $0.name == "password" }.compactMap(\.value) ?? []
                values.append(contentsOf: fragmentValues)
            }
            if values.count > 1 {
                throw CloudError.requestFailed("链接包含多个提取码，请手动填写。")
            }
            var code = values.count == 1 ? values[0].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            if cloud == .pan115, code.isEmpty {
                code = Pan115Provider.commandPasscode(from: url) ?? ""
            }
            if code.isEmpty,
               let match = input.range(of: #"(提取码|访问码|密码)[：:\s]*[A-Za-z0-9]{4,8}(?![A-Za-z0-9])"#,
                                       options: .regularExpression),
               let separator = input[match].range(of: #"[A-Za-z0-9]{4,8}$"#, options: .regularExpression) {
                code = String(input[separator])
            }
            self.passcode = code
        } else {
            self.passcode = enteredPasscode
        }
        provider = cloud == .quark ? nil : cloud
    }

    func baiduPageURL() throws -> URL {
        guard cloud == .baidu, var parts = URLComponents(string: url),
              let link = parts.url, BaiduProvider().shareID(from: link) == id else { throw CloudError.invalidResponse }
        if !passcode.isEmpty { parts.queryItems = [URLQueryItem(name: "pwd", value: passcode)] }
        guard let page = parts.url else { throw CloudError.invalidResponse }
        return page
    }
}

func autofilledSharePasscode(previous: String, input: String, currentPasscode: String) -> String? {
    guard currentPasscode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let old = Array(previous)
    let new = Array(input)
    let prefix = zip(old, new).prefix { $0 == $1 }.count
    let oldRemainder = old.dropFirst(prefix)
    let newRemainder = new.dropFirst(prefix)
    let suffix = zip(oldRemainder.reversed(), newRemainder.reversed()).prefix { $0 == $1 }.count
    guard new.count - prefix - suffix > 1,
          let reference = try? CloudShareReference(input: input, passcode: ""),
          !reference.passcode.isEmpty else { return nil }
    return reference.passcode
}

struct CloudFileEntry: Decodable, Identifiable {
    let id: String
    let name: String
    let size: Int64?
    let isDirectory: Bool
    let token: String?
    var contentHashes: [ContentHash] = []

    enum CodingKeys: String, CodingKey {
        case id = "fid", name = "file_name", size
        case isDirectory = "dir", token = "share_fid_token"
        case md5, sha1, sha256
    }

    init(id: String, name: String, size: Int64?, isDirectory: Bool, token: String?) {
        self.id = id
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.token = token
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        size = try values.decodeIfPresent(Int64.self, forKey: .size)
        isDirectory = try values.decode(Bool.self, forKey: .isDirectory)
        token = try values.decodeIfPresent(String.self, forKey: .token)
        contentHashes = try [
            ContentHash.parse(values.decodeIfPresent(String.self, forKey: .sha256), algorithm: .sha256),
            ContentHash.parse(values.decodeIfPresent(String.self, forKey: .sha1), algorithm: .sha1),
            ContentHash.parse(values.decodeIfPresent(String.self, forKey: .md5), algorithm: .md5)
        ].compactMap { $0 }
    }
}

struct CloudDownloadCandidate {
    let entry: CloudFileEntry
    let directoryID: String
    let subdirectories: [String]
}

struct CloudScopedDownloadCookie {
    let name: String
    let value: String
    let host: String
    let path: String
}

struct CloudShareSource {
    let shareID: String
    let fileID: String
    let shareToken: String
    let fileToken: String
    let directoryID: String
    let fileName: String?
    let fileSize: Int64?

    init(shareID: String, fileID: String, shareToken: String, fileToken: String, directoryID: String = "0",
         fileName: String? = nil, fileSize: Int64? = nil) {
        self.shareID = shareID
        self.fileID = fileID
        self.shareToken = shareToken
        self.fileToken = fileToken
        self.directoryID = directoryID
        self.fileName = fileName
        self.fileSize = fileSize
    }
}

enum TemporaryFolderCleanup {
    case retained, absent, nonEmpty
}

protocol CloudDownloadService {
    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource
    func directLink(source: CloudShareSource) async throws -> URL
    func createTemporaryDirectory(name: String) async throws -> String
    func sharedTemporaryDirectory(name: String) async throws -> String
    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String
    func beginTransfer(source: CloudShareSource, directoryID: String, directoryName: String) async throws -> String
    func transferResult(taskID: String) async throws -> String
    func storedLink(fileID: String) async throws -> URL
    func alternateStoredLink(fileID: String) async throws -> URL
    func storedLink(fileID: String, directoryID: String?) async throws -> URL
    func alternateStoredLink(fileID: String, directoryID: String?) async throws -> URL
    func downloadCookie(for url: URL) async throws -> CloudScopedDownloadCookie?
    func downloadHashes(for url: URL) async -> [ContentHash]
    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount
    func deleteCopy(fileID: String) async throws
    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws
    func cleanupTransfer(fileID: String, sourceID: String, directoryID: String?, taskID: UUID) async throws -> TemporaryFolderCleanup
}

extension CloudDownloadService {
    func downloadHashes(for url: URL) async -> [ContentHash] { [] }

    func sharedTemporaryDirectory(name: String) async throws -> String {
        try await createTemporaryDirectory(name: name)
    }

    func storedLink(fileID: String, directoryID: String?) async throws -> URL {
        try await storedLink(fileID: fileID)
    }

    func alternateStoredLink(fileID: String, directoryID: String?) async throws -> URL {
        try await alternateStoredLink(fileID: fileID)
    }

    func downloadCookie(for url: URL) async throws -> CloudScopedDownloadCookie? { nil }

    func beginTransfer(source: CloudShareSource, directoryID: String, directoryName: String) async throws -> String {
        try await beginTransfer(source: source, directoryID: directoryID)
    }

    func cleanupTransfer(fileID: String, sourceID: String, directoryID: String?, taskID: UUID) async throws -> TemporaryFolderCleanup {
        try await deleteCopy(fileID: fileID, sourceID: sourceID, directoryID: directoryID)
        return .retained
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard !fileID.isEmpty, fileID != "0", fileID != sourceID, fileID != directoryID else {
            throw CloudError.requestFailed("转存文件标识异常，未执行清理。")
        }
        try await deleteCopy(fileID: fileID)
    }
}

protocol CloudShareService {
    func token(for share: CloudShareReference) async throws -> String
    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry]
}

protocol CloudDriveListing {
    func listDrive(directory: String) async throws -> [CloudFileEntry]
}

protocol CloudDriveService: CloudDownloadService, CloudShareService, CloudDriveListing {}

enum CloudHTTPErrorHint {
    case frequency
    case capacity

    init?(message: String?) {
        let detail = message?.lowercased() ?? ""
        if detail.contains("频繁") || detail.contains("频率限制")
            || detail.contains("rate limit") || detail.contains("too many requests") {
            self = .frequency
        } else if detail.contains("空间不足") || detail.contains("容量不足")
                    || detail.contains("storage is full") || detail.contains("not enough space") {
            self = .capacity
        } else {
            return nil
        }
    }

    var description: String {
        switch self {
        case .frequency: return "网盘响应提及请求频率，请稍后重试。"
        case .capacity: return "网盘响应提及空间不足，请检查网盘容量。"
        }
    }
}

enum CloudServiceError: LocalizedError {
    case rejected(Int, String?)
    case transferFailed(Int, String?)
    case http(Int, Int?, hint: CloudHTTPErrorHint? = nil)

    var errorDescription: String? {
        switch self {
        case let .http(status, code, hint):
            let description: String
            if let code, code != 0 {
                description = "网盘请求失败（HTTP \(status)，代码 \(code)）。"
            } else {
                description = "网盘请求失败（HTTP \(status)）。"
            }
            return description + (hint?.description ?? "")
        case let .rejected(code, message), let .transferFailed(code, message):
            let detail = message?.lowercased() ?? ""
            if detail.contains("容量不足") || detail.contains("空间不足")
                || detail.contains("storage is full") || detail.contains("not enough space") {
                return "网盘响应提及空间不足，请检查网盘容量。"
            }
            let description = message.flatMap { $0.isEmpty ? nil : $0 } ?? "代码 \(code)"
            return "网盘请求失败：\(description)"
        }
    }
}

func filterShareEntries(_ entries: [CloudFileEntry], query: String) -> [CloudFileEntry] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
}

func shareEntriesForDownload(_ entries: [CloudFileEntry], selection: Set<String>?) -> [CloudFileEntry] {
    guard let selection else { return entries }
    return entries.filter { selection.contains($0.id) }
}

func toggleVisibleShareSelection(_ selection: Set<String>, visible: Set<String>) -> Set<String> {
    guard !visible.isEmpty else { return selection }
    if visible.isSubset(of: selection) { return selection.subtracting(visible) }
    return selection.union(visible)
}

func collectShareFiles(
    _ entries: [CloudFileEntry], directoryID: String,
    list: (String) async throws -> [CloudFileEntry]
) async throws -> [CloudDownloadCandidate] {
    var pending = entries.reversed().map { ($0, directoryID, [String]()) }
    var visited = Set<String>()
    var files: [CloudDownloadCandidate] = []
    while let (entry, parentID, path) = pending.popLast() {
        try Task.checkCancellation()
        guard !entry.id.isEmpty, visited.insert(entry.id).inserted else {
            throw CloudError.requestFailed("网盘目录包含无效或重复的文件，请刷新后重试。")
        }
        if entry.isDirectory {
            let children = try await list(entry.id)
            let childPath = path + [entry.name]
            pending.append(contentsOf: children.reversed().map { ($0, entry.id, childPath) })
        } else {
            files.append(CloudDownloadCandidate(entry: entry, directoryID: parentID, subdirectories: path))
        }
    }
    return files
}
