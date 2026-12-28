import Foundation

public enum DownloadInputError: LocalizedError {
    case invalidURL

    public var errorDescription: String? {
        "请输入有效的 HTTP 或 HTTPS 文件直链。"
    }
}

public enum DownloadUtilities {
    public static func parseURL(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            throw DownloadInputError.invalidURL
        }
        return url
    }

    public static func safeFilename(_ suggested: String?) -> String {
        let name = (suggested ?? "").replacingOccurrences(of: "\\", with: "/")
        let last = (name as NSString).lastPathComponent
        guard !last.isEmpty, last != ".", last != "..", last != "/" else {
            return "download"
        }
        return last
    }

    public static func moveToAvailableFilename(
        from temporaryURL: URL,
        to directory: URL,
        suggestedFilename: String?
    ) throws -> URL {
        let filename = safeFilename(suggestedFilename)
        var index = 0

        while true {
            let candidate = numberedFilename(filename, index: index)
            let destination = directory.appendingPathComponent(candidate, isDirectory: false)
            do {
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                return destination
            } catch {
                guard (error as NSError).domain == NSCocoaErrorDomain,
                      (error as NSError).code == NSFileWriteFileExistsError else {
                    throw error
                }
                index += 1
            }
        }
    }

    public static func numberedFilename(_ suggested: String, index: Int) -> String {
        let filename = safeFilename(suggested)
        guard index > 0 else { return filename }
        let path = filename as NSString
        let ext = path.pathExtension
        let base = ext.isEmpty ? filename : path.deletingPathExtension
        return "\(base) (\(index))\(ext.isEmpty ? "" : ".\(ext)")"
    }
}
