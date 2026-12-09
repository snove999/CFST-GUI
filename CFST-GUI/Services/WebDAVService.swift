// WebDAVService.swift
// WebDAV 测试 / 备份 / 还原：PUT / GET / PROPFIND，Basic Auth，超时 20s。
// 密码由调用方从 KeychainService 取出后传入本服务，
// 本文件不直接读 Keychain、不打日志输出密码。

import Foundation

public enum WebDAVError: Error, LocalizedError {
    case invalidURL(String)
    case httpError(Int, String)
    case missingCredentials

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let m): return "WebDAV 地址无效：\(m)"
        case .httpError(let code, let body): return "WebDAV 请求失败（HTTP \(code)）：\(body)"
        case .missingCredentials: return "WebDAV 需要用户名与密码"
        }
    }
}

/// WebDAV 备份文件信息（PROPFIND 解析结果）。
public struct WebDAVFileInfo: Sendable {
    public var href: String
    public var displayName: String
    public var contentLength: Int64?
    public var lastModified: String?
}

/// WebDAV 服务：备份（PUT）、还原（GET）、列表/连通性测试（PROPFIND）。
public actor WebDAVService {

    public static let shared = WebDAVService()
    public static let timeout: TimeInterval = 20

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.timeout
        config.timeoutIntervalForResource = Self.timeout
        self.session = URLSession(configuration: config)
    }

    /// 连通性测试：对 baseURL 做 PROPFIND（Depth: 0），成功即通。
    /// baseURL 例：https://dav.example.com/cfst-gui/
    @discardableResult
    public func testConnection(baseURL: String, username: String, password: String) async throws -> Bool {
        guard let url = URL(string: baseURL) else {
            throw WebDAVError.invalidURL(baseURL)
        }
        let (_, http) = try await request(url: url, method: "PROPFIND", username: username, password: password, body: nil, depth: "0")
        guard (200...299).contains(http.statusCode) || http.statusCode == 207 else {
            throw WebDAVError.httpError(http.statusCode, "")
        }
        return true
    }

    /// 列出 baseURL 下的文件（PROPFIND Depth: 1，解析 displayname/getcontentlength）。
    public func listFiles(baseURL: String, username: String, password: String) async throws -> [WebDAVFileInfo] {
        guard let url = URL(string: baseURL) else {
            throw WebDAVError.invalidURL(baseURL)
        }
        let (data, http) = try await request(url: url, method: "PROPFIND", username: username, password: password, body: nil, depth: "1")
        guard (200...299).contains(http.statusCode) || http.statusCode == 207 else {
            throw WebDAVError.httpError(http.statusCode, shortBody(data))
        }
        return parsePropfind(data)
    }

    /// 备份：PUT 本地文件到 WebDAV 指定路径。
    public func backup(localFileURL: URL, remoteURL: String, username: String, password: String) async throws {
        guard let url = URL(string: remoteURL) else {
            throw WebDAVError.invalidURL(remoteURL)
        }
        let data = try Data(contentsOf: localFileURL)
        let (_, http) = try await request(url: url, method: "PUT", username: username, password: password, body: data)
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.httpError(http.statusCode, "")
        }
    }

    /// 还原：GET 远程文件写到本地路径（原子写）。
    @discardableResult
    public func restore(remoteURL: String, localFileURL: URL, username: String, password: String) async throws -> URL {
        guard let url = URL(string: remoteURL) else {
            throw WebDAVError.invalidURL(remoteURL)
        }
        let (data, http) = try await request(url: url, method: "GET", username: username, password: password, body: nil)
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.httpError(http.statusCode, shortBody(data))
        }
        try data.write(to: localFileURL, options: [.atomic])
        return localFileURL
    }

    // MARK: - 内部

    private func request(
        url: URL, method: String, username: String, password: String,
        body: Data?, depth: String? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        guard !username.isEmpty, !password.isEmpty else {
            throw WebDAVError.missingCredentials
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        // Basic Auth：密码只放请求头，不打日志。
        let credentials = Data("\(username):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        if let depth {
            request.setValue(depth, forHTTPHeaderField: "Depth")
            request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.httpError(0, "无 HTTP 响应")
        }
        return (data, http)
    }

    private func shortBody(_ data: Data) -> String {
        String(decoding: data.prefix(300), as: UTF8.self)
    }

    /// 最小 PROPFIND 解析：按 <d:response> 块抽 displayname / getcontentlength / getlastmodified。
    private func parsePropfind(_ data: Data) -> [WebDAVFileInfo] {
        guard let xml = String(data: data, encoding: .utf8) else { return [] }
        var results = [WebDAVFileInfo]()
        // 不引入 XMLParser 的复杂状态机：按 response 块切分后逐块抽字段。
        let blocks = xml.components(separatedBy: "<d:response>").dropFirst()
        for block in blocks {
            func field(_ names: [String]) -> String? {
                for name in names {
                    if let start = block.range(of: "<\(name)>"),
                       let end = block.range(of: "</\(name)>", range: start.upperBound..<block.endIndex) {
                        return String(block[start.upperBound..<end.lowerBound])
                    }
                }
                return nil
            }
            guard let href = field(["d:href", "href"]) else { continue }
            let name = field(["d:displayname", "displayname"])
                ?? href.split(separator: "/").last.map(String.init)
                ?? href
            results.append(WebDAVFileInfo(
                href: href,
                displayName: name,
                contentLength: field(["d:getcontentlength", "getcontentlength"]).flatMap(Int64.init),
                lastModified: field(["d:getlastmodified", "getlastmodified"])
            ))
        }
        return results
    }
}
