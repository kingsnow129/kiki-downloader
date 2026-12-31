import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI

private struct QuarkQRResponse: Decodable {
    struct DataValue: Decodable {
        struct Members: Decodable {
            let token: String?
            let serviceTicket: String?

            enum CodingKeys: String, CodingKey {
                case token
                case serviceTicket = "service_ticket"
            }
        }
        let members: Members?
    }
    let status: Int
    let message: String?
    let data: DataValue?
}

final class QuarkLoginClient {
    private let session: URLSession

    init(session: URLSession = URLSession(configuration: NetworkProxy.configuration())) {
        self.session = session
    }

    func newQRCode() async throws -> (token: String, url: URL) {
        var components = URLComponents(string: "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "v", value: "1.2"),
            URLQueryItem(name: "request_id", value: UUID().uuidString.replacingOccurrences(of: "-", with: ""))
        ]
        let result: QuarkQRResponse = try await request(components.url!)
        guard result.status == 2000000, let token = result.data?.members?.token, !token.isEmpty else {
            throw CloudError.requestFailed(result.message ?? "无法生成夸克登录二维码。")
        }
        var scan = URLComponents(string: "https://su.quark.cn/4_eMHBJ")!
        scan.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "ssb", value: "weblogin"),
            URLQueryItem(name: "uc_param_str", value: ""),
            URLQueryItem(name: "uc_biz_str", value: "S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0")
        ]
        return (token, scan.url!)
    }

    func waitForLogin(token: String, progress: @escaping @MainActor (String) -> Void) async throws -> CloudAccount {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var components = URLComponents(string: "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken")!
            components.queryItems = [
                URLQueryItem(name: "token", value: token),
                URLQueryItem(name: "client_id", value: "532"),
                URLQueryItem(name: "v", value: "1.2")
            ]
            let result: QuarkQRResponse = try await request(components.url!)
            if let ticket = result.data?.members?.serviceTicket, !ticket.isEmpty {
                await progress("正在验证账号…")
                return try await exchange(ticket: ticket)
            }
            switch result.status {
            case 50004001:
                await progress("请使用夸克 App 扫码。")
            case 50004002, 50004003:
                throw CloudError.expired
            case 2000000:
                await progress("已扫码，请在手机上确认。")
            default:
                throw CloudError.requestFailed(result.message ?? "夸克登录状态异常（\(result.status)）。")
            }
        }
        throw CloudError.expired
    }

    private func exchange(ticket: String) async throws -> CloudAccount {
        var components = URLComponents(string: "https://pan.quark.cn/account/info")!
        components.queryItems = [
            URLQueryItem(name: "st", value: ticket),
            URLQueryItem(name: "lw", value: "scan"),
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "platform", value: "pc")
        ]
        let result: CommonCloudAccountResponse = try await request(components.url!)
        return try account(from: result)
    }

    func verifyWebLogin(cookies: [HTTPCookie]) async throws -> CloudAccount {
        guard let storage = session.configuration.httpCookieStorage else {
            throw CloudError.requestFailed("无法创建夸克登录会话。")
        }
        let allowed = cookies.filter(Self.isQuarkCookie)
        allowed.forEach { storage.setCookie($0) }
        let panURL = URL(string: "https://pan.quark.cn/")!
        let driveURL = URL(string: "https://drive-pc.quark.cn/")!
        let usable = (storage.cookies(for: panURL) ?? []) + (storage.cookies(for: driveURL) ?? [])
        guard usable.contains(where: { ($0.name == "__pus" || $0.name == "__puus") && !$0.value.isEmpty }) else {
            throw CloudError.requestFailed("未检测到夸克登录状态，请先在网页中完成登录。")
        }
        var components = URLComponents(string: "https://pan.quark.cn/account/info")!
        components.queryItems = [
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "platform", value: "pc")
        ]
        let result: CommonCloudAccountResponse = try await request(components.url!)
        return try account(from: result)
    }

    private static func isQuarkCookie(_ cookie: HTTPCookie) -> Bool {
        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return (domain == "quark.cn" || domain.hasSuffix(".quark.cn"))
            && (cookie.expiresDate == nil || cookie.expiresDate! > Date())
    }

    private func account(from result: CommonCloudAccountResponse) throws -> CloudAccount {
        guard result.success, let info = result.data else {
            throw CloudError.requestFailed("登录后未能验证夸克账号，请重试。")
        }
        let responseID = [info.id, info.accountID, info.uid, info.userID]
            .compactMap { $0?.value }.first { !$0.isEmpty }
        guard responseID != nil || (info.nickname?.isEmpty == false) else {
            throw CloudError.requestFailed("登录后未能验证夸克账号，请重试。")
        }
        let cookies = (session.configuration.httpCookieStorage?.cookies ?? []).filter(Self.isQuarkCookie)
        guard cookies.contains(where: { ($0.name == "__pus" || $0.name == "__puus") && !$0.value.isEmpty }) else {
            throw CloudError.requestFailed("登录后未取得夸克登录凭证，请重试。")
        }
        guard let id = responseID
                ?? cookies.first(where: { $0.name == "__uid" })?.value,
              !id.isEmpty else {
            throw CloudError.requestFailed("登录后未取得夸克账号标识，请重试。")
        }
        let name = info.nickname.flatMap { $0.isEmpty ? nil : $0 } ?? "夸克用户"
        return CloudAccount(id: id, name: name,
                            cookies: cookies.map(CloudCookie.init))
    }

    private func request<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await session.diagnosticData(for: URLRequest(url: url))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse).map { "（HTTP \($0.statusCode)）" } ?? ""
            throw CloudError.requestFailed("无法连接夸克\(status)。")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
    }
}

@MainActor
private final class QuarkLoginModel: ObservableObject {
    @Published var qrImage: NSImage?
    @Published var message = "正在生成二维码…"
    @Published var error: String?
    @Published var attempt = UUID()

    func run(accounts: CloudAccounts, onSuccess: () -> Void) async {
        qrImage = nil
        error = nil
        message = "正在生成二维码…"
        do {
            let client = QuarkLoginClient()
            let qr = try await client.newQRCode()
            try Task.checkCancellation()
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(qr.url.absoluteString.utf8)
            guard let output = filter.outputImage,
                  let image = CIContext().createCGImage(output, from: output.extent) else {
                throw CloudError.requestFailed("无法生成登录二维码。")
            }
            qrImage = NSImage(cgImage: image, size: NSSize(width: 220, height: 220))
            message = "请使用夸克 App 扫码。"
            let account = try await client.waitForLogin(token: qr.token) { self.message = $0 }
            try Task.checkCancellation()
            try accounts.add(account)
            onSuccess()
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct QuarkLoginView: View {
    @ObservedObject var accounts: CloudAccounts
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QuarkLoginModel()

    var body: some View {
        VStack(spacing: 16) {
            Text("登录夸克网盘").font(.title2.bold())
            if let qrImage = model.qrImage {
                Image(nsImage: qrImage).interpolation(.none).resizable().frame(width: 200, height: 200)
                    .padding(10).background(Color.white)
            } else if model.error == nil {
                ProgressView().frame(width: 220, height: 220)
            }
            Text(model.error ?? model.message).foregroundColor(model.error == nil ? .secondary : .red)
            HStack {
                Button("取消") { dismiss() }
                if model.error != nil {
                    Button("重试") { model.attempt = UUID() }
                }
            }
        }
        .padding(24)
        .frame(minWidth: 350, minHeight: 340)
        .task(id: model.attempt) {
            await model.run(accounts: accounts) { dismiss() }
        }
    }
}
