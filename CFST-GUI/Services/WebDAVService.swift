// WebDAVService.swift
// WebDAV 测试 / 备份 / 还原：PUT / GET / PROPFIND，Basic Auth，超时 20s。
// 密码由调用方从 KeychainService 取出后传入本服务，
// 本文件不直接读 Keychain、不打日志输出密码。

import Foundation

public enum WebDAVError: Error, LocalizedError {
    case invalidURL(String)
    case httpError(Int, String)
    case missingCredentials
    case invalidContent(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let m): return "WebDAV 地址无效：\(m)"
        case .httpError(let code, let body): return "WebDAV 请求失败（HTTP \(code)）：\(body)"
        case .missingCredentials: return "WebDAV 需要用户名与密码"
        case .invalidContent(let m): return "WebDAV 还原内容无效：\(m)"
        }
    }
}

/// WebDAV 服务：备份（PUT）、还原（GET）、连通性测试（PROPFIND）。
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
        let (data, http) = try await request(url: url, method: "PROPFIND", username: username, password: password, body: nil, depth: "0")
        guard (200...299).contains(http.statusCode) || http.statusCode == 207 else {
            throw WebDAVError.httpError(http.statusCode, shortBody(data))
        }
        return true
    }

    /// 备份：PUT 本地文件到 WebDAV 指定路径。
    public func backup(localFileURL: URL, remoteURL: String, username: String, password: String) async throws {
        guard let url = URL(string: remoteURL) else {
            throw WebDAVError.invalidURL(remoteURL)
        }
        let data = try Data(contentsOf: localFileURL)
        let (responseData, http) = try await request(url: url, method: "PUT", username: username, password: password, body: data)
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.httpError(http.statusCode, shortBody(responseData))
        }
    }

    /// 还原：GET 远程文件写到本地路径（原子写）。
    /// 先校验内容是合法配置信封（JSON 对象、含 config_snapshot 字典、
    /// schema_version 必须是我们认识的版本），不对直接抛错、不写本地文件；
    /// 否则调用方把垃圾写进正式配置后，下次启动只能回退默认配置。
    @discardableResult
    public func restore(remoteURL: String, localFileURL: URL, username: String, password: String) async throws -> URL {
        guard let url = URL(string: remoteURL) else {
            throw WebDAVError.invalidURL(remoteURL)
        }
        let (data, http) = try await request(url: url, method: "GET", username: username, password: password, body: nil)
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.httpError(http.statusCode, shortBody(data))
        }
        try validateConfigData(data)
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
        // Basic Auth 是明文 base64，只允许 https：http 会把密码明文发上网。
        guard url.scheme?.lowercased() == "https" else {
            throw WebDAVError.invalidURL("仅支持 https（\(url.scheme ?? "无 scheme") 不安全）")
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

    /// 校验还原内容：必须是配置信封 JSON——顶层对象、含 config_snapshot
    /// 字典、schema_version 是当前版本。只做结构校验，不解具体配置字段。
    private func validateConfigData(_ data: Data) throws {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["config_snapshot"] is [String: Any] else {
            throw WebDAVError.invalidContent("不是配置 JSON（缺少 config_snapshot）")
        }
        guard let version = json["schema_version"] as? String,
              version == ConfigSchema.version else {
            throw WebDAVError.invalidContent("schema_version 缺失或不是 \(ConfigSchema.version)")
        }
    }
}
