// GitHubExportService.swift
// GitHub 导出：用 PAT 调 GitHub Contents API，把 result.csv 写到
// 指定仓库/分支，topN 20，超时 20s。失败返回错误，不吞掉。
// PAT 由调用方从 KeychainService 取出后传入，本文件不直接读 Keychain、
// 不打日志输出 PAT。

import Foundation

public enum GitHubExportError: Error, LocalizedError {
    case invalidInput(String)
    case httpError(Int, String)
    case apiError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let m): return "GitHub 导出参数无效：\(m)"
        case .httpError(let code, let body): return "GitHub 请求失败（HTTP \(code)）：\(body)"
        case .apiError(let m): return "GitHub 返回错误：\(m)"
        }
    }
}

/// GitHub 导出目标。
public struct GitHubExportTarget: Sendable {
    public var owner: String
    public var repo: String
    public var branch: String
    /// 仓库内路径，如 "result.csv"。
    public var path: String

    public init(owner: String, repo: String, branch: String = "main", path: String = "result.csv") {
        self.owner = owner; self.repo = repo; self.branch = branch; self.path = path
    }
}

public actor GitHubExportService {

    public static let shared = GitHubExportService()
    public static let timeout: TimeInterval = 20
    /// 导出取前 N 条（默认 20）。
    public static let defaultTopN = 20

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.timeout
        config.timeoutIntervalForResource = Self.timeout
        self.session = URLSession(configuration: config)
    }

    /// 导出 result.csv 文本（调用方用 CSVExporter.csvString 生成，
    /// 取前 topN 条后传入）。已存在同路径文件时先 GET 取 sha 再覆盖更新。
    /// 返回提交后文件的 html_url。
    @discardableResult
    public func exportCSV(
        csvText: String, target: GitHubExportTarget, personalAccessToken: String,
        commitMessage: String? = nil
    ) async throws -> String {
        guard !personalAccessToken.isEmpty else {
            throw GitHubExportError.invalidInput("缺少 GitHub PAT")
        }
        guard !target.owner.isEmpty, !target.repo.isEmpty, !target.path.isEmpty,
              let contentsURL = contentsURL(for: target) else {
            throw GitHubExportError.invalidInput("缺少 owner / repo / path 或含非法字符")
        }
        let existingSHA = try await existingFileSHA(url: contentsURL, token: personalAccessToken, branch: target.branch)

        struct PutBody: Encodable {
            var message: String
            var content: String
            var branch: String
            var sha: String?
        }
        let body = PutBody(
            message: commitMessage ?? "Update \(target.path) via CFST-GUI",
            content: Data(csvText.utf8).base64EncodedString(),
            branch: target.branch,
            sha: existingSHA
        )
        var request = URLRequest(url: contentsURL)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(personalAccessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubExportError.httpError(0, "无 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw GitHubExportError.httpError(http.statusCode, shortBody(data))
        }
        struct PutResponse: Decodable {
            struct Content: Decodable { var html_url: String? }
            var content: Content?
        }
        if let decoded = try? JSONDecoder().decode(PutResponse.self, from: data),
           let url = decoded.content?.html_url {
            return url
        }
        return "https://github.com/\(target.owner)/\(target.repo)/blob/\(target.branch)/\(target.path)"
    }

    /// 取前 topN 条导出：调用方传已按质量排好序的完整 CSV 文本，
    /// 本函数只截断到 header + 前 topN 行，不重新排序。
    /// 按逻辑行切分：字段里的 \n 被双引号包着（RFC 4180），不能按物理换行切。
    public static func topNCSV(_ csvText: String, topN: Int = defaultTopN) -> String {
        let lines = logicalLines(csvText)
        guard let header = lines.first else { return csvText }
        let rows = lines.dropFirst().prefix(max(topN, 0))
        return ([header] + rows).joined(separator: "\n") + "\n"
    }

    /// 按 CSV 逻辑行切分：双引号内的换行属于字段内容，不切分；
    /// 双引号翻倍（""）是转义引号，不改变引号状态。
    private static func logicalLines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                if inQuotes, i + 1 < chars.count, chars[i + 1] == "\"" {
                    current.append(ch)
                    current.append(chars[i + 1])
                    i += 2
                    continue
                }
                inQuotes.toggle()
                current.append(ch)
                i += 1
            } else if ch == "\n", !inQuotes {
                lines.append(current)
                current = ""
                i += 1
            } else if ch == "\r", !inQuotes {
                i += 1
            } else {
                current.append(ch)
                i += 1
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    /// 共享的导出目标构造：ResultsView（手动导出）用它，
    /// 不各自再写 owner/repo 判断。owner/repo/PAT 任一为空返回 nil，
    /// 调用方只显示“未配置仓库/Token”、不发起请求。
    public static func configuredTarget(github: GitHubConfig, personalAccessToken: String?) -> GitHubExportTarget? {
        let config = github.normalized()
        guard !config.owner.isEmpty, !config.repo.isEmpty,
              let token = personalAccessToken, !token.isEmpty else {
            return nil
        }
        return GitHubExportTarget(owner: config.owner, repo: config.repo, branch: config.branch)
    }

    /// 连通性测试：GET /repos/{owner}/{repo}，200 即通，返回仓库 full_name。
    /// 复用 session，超时 20s（URLSessionConfiguration 已设）。
    /// 未配置（owner/repo/PAT 缺一）时抛 invalidInput，不发起请求。
    public func testConnection(github: GitHubConfig, personalAccessToken: String?) async throws -> String {
        guard let target = Self.configuredTarget(github: github, personalAccessToken: personalAccessToken),
              let token = personalAccessToken, !token.isEmpty,
              let url = repoURL(for: target) else {
            throw GitHubExportError.invalidInput("未配置仓库/Token")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubExportError.httpError(0, "无 HTTP 响应")
        }
        guard http.statusCode == 200 else {
            throw GitHubExportError.httpError(http.statusCode, shortBody(data))
        }
        struct RepoResponse: Decodable { var full_name: String? }
        if let decoded = try? JSONDecoder().decode(RepoResponse.self, from: data),
           let fullName = decoded.full_name, !fullName.isEmpty {
            return fullName
        }
        return "\(target.owner)/\(target.repo)"
    }

    // MARK: - 内部

    private func repoURL(for target: GitHubExportTarget) -> URL? {
        func encode(_ s: String) -> String? {
            s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        }
        guard let owner = encode(target.owner),
              let repo = encode(target.repo) else { return nil }
        return URL(string: "https://api.github.com/repos/\(owner)/\(repo)")
    }

    private func contentsURL(for target: GitHubExportTarget) -> URL? {
        // path 可能含子目录：按段编码，斜杠保留。
        func encode(_ s: String) -> String? {
            s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        }
        guard let owner = encode(target.owner),
              let repo = encode(target.repo) else { return nil }
        let encodedPath = target.path.split(separator: "/")
            .map { encode(String($0)) ?? String($0) }
            .joined(separator: "/")
        return URL(string: "https://api.github.com/repos/\(owner)/\(repo)/contents/\(encodedPath)")
    }

    /// 已存在文件返回其 sha（用于 PUT 更新）；不存在返回 nil（走创建）。
    /// 其他错误直接抛出，不吞掉。200 但解析不出文件对象（如路径是目录，
    /// 返回的是数组）也抛错：此时若按 nil 走创建，PUT 会因缺 sha 报 422。
    private func existingFileSHA(url: URL, token: String, branch: String) async throws -> String? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "ref", value: branch)]
        guard let urlWithRef = components?.url else {
            throw GitHubExportError.invalidInput("GitHub 请求 URL 构造失败")
        }
        var request = URLRequest(url: urlWithRef)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubExportError.httpError(0, "无 HTTP 响应")
        }
        if http.statusCode == 404 { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw GitHubExportError.httpError(http.statusCode, shortBody(data))
        }
        struct GetResponse: Decodable { var sha: String? }
        let decoded: GetResponse
        do {
            decoded = try JSONDecoder().decode(GetResponse.self, from: data)
        } catch {
            throw GitHubExportError.apiError("GitHub 返回的文件信息无法解析：\(error.localizedDescription)")
        }
        guard let sha = decoded.sha, !sha.isEmpty else {
            throw GitHubExportError.apiError("GitHub 返回的文件信息缺少 sha")
        }
        return sha
    }

    private func shortBody(_ data: Data) -> String {
        String(decoding: data.prefix(300), as: UTF8.self)
    }
}
