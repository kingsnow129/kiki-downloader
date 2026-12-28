import AppKit
import Foundation
import KikiCore

private let hostName = "local.kiki.downloader"

private struct Request: Decodable {
    let url: String
}

private struct Response: Encodable {
    let ok: Bool
    let error: String?
}

private struct HostManifest: Encodable {
    let name: String
    let description: String
    let path: String
    let type = "stdio"
    let allowed_origins: [String]
}

private final class LaunchResult {
    private let lock = NSLock()
    private var result: Result<Void, Error>?

    func set(_ result: Result<Void, Error>) {
        lock.lock()
        defer { lock.unlock() }
        self.result = result
    }

    func get() -> Result<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

private enum HostError: LocalizedError {
    case invalidMessage, invalidExtensionID, invalidApp, launchTimeout
    case launchFailed

    var errorDescription: String? {
        switch self {
        case .invalidMessage: return "浏览器消息无效或过大。"
        case .invalidExtensionID: return "扩展 ID 应为 32 位 a 到 p 的小写字母。"
        case .invalidApp: return "无法找到下载器应用，请重新构建并安装浏览器连接。"
        case .launchTimeout: return "启动下载器超时。"
        case .launchFailed: return "无法启动下载器。"
        }
    }
}

private func executableURL() -> URL {
    URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
}

private func appURL() throws -> URL {
    let executable = executableURL()
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard app.pathExtension == "app",
          FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Info.plist").path) else {
        throw HostError.invalidApp
    }
    return app
}

private func install(extensionID: String) throws {
    guard extensionID.utf8.count == 32,
          extensionID.utf8.allSatisfy({ (97...112).contains($0) }) else {
        throw HostError.invalidExtensionID
    }
    _ = try appURL()
    let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let manifest = HostManifest(name: hostName, description: "Kiki 下载器浏览器连接",
                                path: executableURL().path,
                                allowed_origins: ["chrome-extension://\(extensionID)/"])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let path = directory.appendingPathComponent("\(hostName).json")
    try encoder.encode(manifest).write(to: path, options: .atomic)
    print("浏览器连接已安装：\(path.path)")
}

private func readExactly(_ count: Int) throws -> Data {
    var result = Data()
    while result.count < count {
        guard let data = try FileHandle.standardInput.read(upToCount: count - result.count),
              !data.isEmpty else { throw HostError.invalidMessage }
        result.append(data)
    }
    return result
}

private func readRequest() throws -> Request {
    let header = try readExactly(4)
    let length = header.enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8 * $1.offset)) }
    guard length > 0, length <= 1_048_576 else { throw HostError.invalidMessage }
    return try JSONDecoder().decode(Request.self, from: readExactly(Int(length)))
}

private func sendResponse(_ response: Response) throws {
    let data = try JSONEncoder().encode(response)
    var length = UInt32(data.count).littleEndian
    let header = withUnsafeBytes(of: &length) { Data($0) }
    try FileHandle.standardOutput.write(contentsOf: header)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private func openInDownloader(_ url: URL) throws {
    let app = try appURL()
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    let result = LaunchResult()
    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration) { runningApp, error in
        if let error {
            result.set(.failure(error))
        } else if runningApp == nil {
            result.set(.failure(HostError.launchFailed))
        } else {
            result.set(.success(()))
        }
    }
    let deadline = Date().addingTimeInterval(15)
    while result.get() == nil && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    guard let outcome = result.get() else { throw HostError.launchTimeout }
    try outcome.get()
}

if CommandLine.arguments.dropFirst().first == "--install" {
    do {
        guard CommandLine.arguments.count == 3 else { throw HostError.invalidExtensionID }
        try install(extensionID: CommandLine.arguments[2])
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
} else {
    do {
        let request = try readRequest()
        try openInDownloader(BrowserLink.make(from: request.url))
        try sendResponse(Response(ok: true, error: nil))
    } catch {
        do {
            try sendResponse(Response(ok: false, error: error.localizedDescription))
        } catch {
            FileHandle.standardError.write(Data("无法向浏览器返回错误：\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
