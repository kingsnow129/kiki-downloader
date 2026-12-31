import Foundation
import SwiftUI

struct CloudCapacity {
    let used: Int64
    let total: Int64
    var displayName: String? = nil
    var remaining: Int64 { max(0, total - used) }

    var estimatedDescription: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return "约 \(formatter.string(fromByteCount: used)) / \(formatter.string(fromByteCount: total))，剩余约 \(formatter.string(fromByteCount: remaining))"
    }

    var description: String {
        let usedText = ByteCountFormatter.string(fromByteCount: used, countStyle: .file)
        let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "\(usedText) / \(totalText)"
    }
}

private struct CommonCloudCapacityResponse: Decodable {
    struct DataValue: Decodable {
        let used: Int64?
        let total: Int64?

        enum CodingKeys: String, CodingKey {
            case used = "use_capacity"
            case total = "total_capacity"
        }
    }

    let code: Int
    let data: DataValue?
}

protocol CloudCapacityLoading {
    func capacity(for account: CloudAccount) async throws -> CloudCapacity
}

struct CloudCapacityClient: CloudCapacityLoading {
    private let makeConfiguration: () -> URLSessionConfiguration

    init(makeConfiguration: @escaping () -> URLSessionConfiguration = { NetworkProxy.configuration() }) {
        self.makeConfiguration = makeConfiguration
    }

    func capacity(for account: CloudAccount) async throws -> CloudCapacity {
        try await account.cloud.definition.capacity(for: account, configuration: makeConfiguration())
    }
}

enum CommonCloudCapacityClient {
    static func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        var components = URLComponents(string: "https://\(account.cloud.apiHost)/1/clouddrive/member")!
        components.queryItems = [
            URLQueryItem(name: "pr", value: account.cloud.product),
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "fetch_subscribe", value: "true"),
            URLQueryItem(name: "fetch_identity", value: "true")
        ]
        let session = try CommonCloudSession(account: account, configuration: configuration)
        let (data, response) = try await session.data(for: URLRequest(url: components.url!))
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        if http.statusCode == 401 {
            throw CloudError.requestFailed("\(account.cloud.title)登录状态可能已失效，请重新登录。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("读取\(account.cloud.title)网盘容量失败（HTTP \(http.statusCode)）。")
        }
        let result: CommonCloudCapacityResponse
        do {
            result = try JSONDecoder().decode(CommonCloudCapacityResponse.self, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
        if result.code == 31001 {
            throw CloudError.requestFailed("\(account.cloud.title)登录状态可能已失效，请重新登录。")
        }
        guard result.code == 0 else {
            throw CloudError.requestFailed("读取\(account.cloud.title)网盘容量失败（代码 \(result.code)）。")
        }
        guard let used = result.data?.used, used >= 0,
              let total = result.data?.total, total > 0 else {
            throw CloudError.invalidResponse
        }
        return CloudCapacity(used: used, total: total)
    }
}

@MainActor
final class CloudCapacityModel: ObservableObject {
    @Published private(set) var capacity: CloudCapacity?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published var refreshID = UUID()
    private let client: CloudCapacityLoading

    init(client: CloudCapacityLoading = CloudCapacityClient()) {
        self.client = client
    }

    func load(account: CloudAccount?) async {
        capacity = nil
        error = nil
        guard let account else {
            loading = false
            return
        }
        loading = true
        do {
            let result = try await client.capacity(for: account)
            try Task.checkCancellation()
            capacity = result
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            loading = false
            self.error = error.localizedDescription
        }
    }
}
