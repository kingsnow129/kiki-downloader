import Foundation
import SwiftUI

enum Pan115CookieInput {
    static func parse(_ input: String) throws -> [HTTPCookie] {
        let invalid = CloudError.requestFailed("Cookie 格式无效，请粘贴完整的 115 请求 Cookie。")
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw invalid
        }
        if text.lowercased().hasPrefix("cookie:") {
            text = String(text.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces)
        }
        var names = Set<String>()
        var cookies: [HTTPCookie] = []
        for field in text.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = field.trimmingCharacters(in: .whitespaces)
            if pair.isEmpty { continue }
            guard let separator = pair.firstIndex(of: "=") else { throw invalid }
            let name = String(pair[..<separator]).trimmingCharacters(in: .whitespaces)
            let value = String(pair[pair.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty,
                  name.utf8.allSatisfy({ (33...126).contains($0) && ![40, 41, 44, 47, 58, 59, 60, 61, 62, 63, 64, 91, 92, 93, 123, 125].contains($0) }),
                  value.utf8.allSatisfy({ (33...126).contains($0) && $0 != 59 && $0 != 44 }),
                  names.insert(name.uppercased()).inserted,
                  let cookie = HTTPCookie(properties: [.name: name, .value: value, .domain: ".115.com",
                                                       .path: "/", .secure: "TRUE"]) else { throw invalid }
            cookies.append(cookie)
        }
        guard !cookies.isEmpty else { throw invalid }
        return cookies
    }

    @MainActor
    static func add(_ input: String, to accounts: CloudAccounts,
                    configuration: URLSessionConfiguration = NetworkProxy.configuration()) async throws {
        let candidate = try await Pan115Provider.verify(cookies: parse(input), configuration: configuration)
        try Task.checkCancellation()
        let existing = accounts.accounts.first {
            $0.cloud == .pan115 && $0.pan115UserID == candidate.pan115UserID
        }
        let names = Set(accounts.accounts.filter { $0.cloud == .pan115 }.map(\.name))
        var index = 1
        while names.contains("115 网盘账号 \(index)") { index += 1 }
        let account = CloudAccount(id: existing?.id ?? candidate.id,
                                   name: existing?.name ?? "115 网盘账号 \(index)",
                                   cookies: candidate.cookies, provider: .pan115,
                                   pan115UserID: candidate.pan115UserID)
        try accounts.add(account)
    }
}

@MainActor
private final class Pan115CookieLoginState: ObservableObject {
    @Published var input = ""
    @Published var error: String?
    @Published var task: Task<Void, Never>?
}

struct Pan115CookieLoginView: View {
    @ObservedObject var accounts: CloudAccounts
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = Pan115CookieLoginState()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("登录 115 网盘").font(.title2.bold())
            Text("粘贴 115 请求的 Cookie。凭证将保存到本机钥匙串，请勿分享。")
                .foregroundStyle(.secondary)
            SecureField("Cookie", text: $state.input)
                .textFieldStyle(.roundedBorder)
            if let error = state.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("取消") { state.task?.cancel(); dismiss() }
                Button(state.task == nil ? "验证并登录" : "验证中…") {
                    state.task = Task { @MainActor in
                        do {
                            try await Pan115CookieInput.add(state.input, to: accounts)
                            state.input = ""
                            dismiss()
                        } catch is CancellationError {
                        } catch {
                            state.error = error.localizedDescription
                        }
                        state.task = nil
                    }
                }
                .disabled(state.task != nil || state.input.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onDisappear { state.task?.cancel(); state.input = "" }
    }
}
