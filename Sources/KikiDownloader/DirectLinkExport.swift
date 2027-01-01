import Foundation
import KikiCore
import Darwin

enum DirectLinkFormat: String, CaseIterable, Identifiable {
    case plain = "纯直链"
    case curl = "curl 命令"
    case aria2 = "aria2c 命令"
    case motrix = "Motrix 界面"

    var id: String { rawValue }
}

struct DirectLinkItem {
    let file: CloudDownloadCandidate
    let url: URL
    let cookie: String?
}

enum DirectLinkSource {
    case drive
    case share(CloudShareReference)
}

func resolveDirectLinks(_ files: [CloudDownloadCandidate], source: DirectLinkSource,
                        client: any CloudDownloadService, account: CloudAccount) async throws -> [DirectLinkItem] {
    if case .share(let reference) = source, reference.cloud != account.cloud {
        throw CloudError.requestFailed("分享链接与网盘账号不匹配。")
    }
    let jar = try CloudCookieJar(account: account, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
    let savedCookies = jar.savedCookies.sorted {
        ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name)
    }
    var result: [DirectLinkItem] = []
    for file in files {
        try Task.checkCancellation()
        do {
            let url: URL
            switch source {
            case .drive:
                url = try await client.storedLink(fileID: file.entry.id, directoryID: file.directoryID)
            case .share(let reference):
                let origin = try await client.source(share: reference, directory: file.directoryID,
                                                     fileID: file.entry.id)
                guard origin.shareID == reference.id, origin.fileID == file.entry.id else {
                    throw CloudError.requestFailed("分享文件来源不匹配。")
                }
                url = try await client.directLink(source: origin)
            }
            guard url.scheme?.lowercased() == "https", url.host != nil,
                  url.user == nil, url.password == nil else {
                throw CloudError.requestFailed("网盘返回的下载地址无效。")
            }
            let scoped = try await client.downloadCookie(for: url)
            if let scoped { try jar.setDownloadCookie(scoped, for: url) }
            var cookies: [String: (name: String, value: String)] = [:]
            for cookie in savedCookies {
                guard !cookie.name.isEmpty, !cookie.name.contains(where: { $0 == ";" || $0 == "=" || $0.isNewline }),
                      !cookie.value.contains(where: \.isNewline) else {
                    throw CloudError.requestFailed("账号 Cookie 格式无效，无法导出。")
                }
                cookies[cookie.name.lowercased()] = (cookie.name, cookie.value)
            }
            if let scoped {
                cookies[scoped.name.lowercased()] = (scoped.name, scoped.value)
            }
            let header = cookies.keys.sorted().compactMap { cookies[$0] }
                .map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            result.append(DirectLinkItem(file: file, url: url, cookie: header.isEmpty ? nil : header))
        } catch {
            try Task.checkCancellation()
            throw CloudError.requestFailed("“\(file.entry.name)”取链失败：\(error.localizedDescription)")
        }
    }
    return result
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func formatDirectLinks(_ items: [DirectLinkItem], provider: CloudProvider, format: DirectLinkFormat) -> String {
    items.map { item in
        let directories = item.file.subdirectories.map { DownloadUtilities.safeFilename($0) }
        let filename = DownloadUtilities.safeFilename(item.file.entry.name)
        let path = (directories + [filename]).joined(separator: "/")
        let cookie = item.cookie
        switch format {
        case .plain:
            return item.url.absoluteString
        case .curl, .aria2:
            let directory = directories.joined(separator: "/")
            let prefix = directory.isEmpty ? "" : "mkdir -p -- \(shellQuote(directory)) && "
            if format == .curl {
                let cookieOption = cookie.map { " --cookie \(shellQuote($0))" } ?? ""
                return prefix + "curl --fail --location --continue-at - --user-agent \(shellQuote(provider.userAgent)) --referer \(shellQuote(provider.referer))\(cookieOption) --output \(shellQuote(path)) -- \(shellQuote(item.url.absoluteString))"
            }
            let headers = ["User-Agent: \(provider.userAgent)", "Referer: \(provider.referer)"]
                + (cookie.map { ["Cookie: \($0)"] } ?? [])
            let options = headers.map { " --header \(shellQuote($0))" }.joined()
            return prefix + "aria2c --continue=true\(options) --dir \(shellQuote(directory.isEmpty ? "." : directory)) --out \(shellQuote(filename)) -- \(shellQuote(item.url.absoluteString))"
        case .motrix:
            return [
                "链接（新建任务）：\(item.url.absoluteString)",
                "文件名（高级）：\(filename)",
                "相对目录：\(directories.isEmpty ? "无" : directories.joined(separator: "/"))",
                "User-Agent（高级）：\(provider.userAgent)",
                "Referer（高级）：\(provider.referer)",
                "Cookie（高级）：\(cookie ?? "无需填写")"
            ].joined(separator: "\n")
        }
    }.joined(separator: format == .motrix ? "\n\n" : "\n") + "\n"
}

func writeDirectLinkExport(_ text: String, to url: URL) throws {
    guard url.isFileURL else { throw CloudError.requestFailed("导出位置不是本地文件。") }
    var status = stat()
    if lstat(url.path, &status) == 0 {
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw CloudError.requestFailed("导出位置不是普通文件。")
        }
    } else if errno != ENOENT {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    var template = Array(url.deletingLastPathComponent().appendingPathComponent(".kiki-export-XXXXXX").path.utf8CString)
    let descriptor = mkstemp(&template)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let temporary = String(cString: template)
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    do {
        guard fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try file.write(contentsOf: Data(text.utf8))
        try file.synchronize()
        try file.close()
        guard rename(temporary, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    } catch {
        if unlink(temporary) != 0 && errno != ENOENT {
            throw CloudError.requestFailed("导出失败且无法清理临时文件 \(temporary)：\(error.localizedDescription)")
        }
        throw error
    }
}
