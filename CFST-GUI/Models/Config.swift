// Config.swift
// CFST-GUI iOS — 配置模型（cfst-gui-config-v2 快照）
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架，无第三方库。全部类型 Codable + Sendable。
//
// 来源说明：
// - ProbeConfig 默认值来自上游 CFST-GUI 代码
//   (internal/kernel/domain/probe/probecore/probe_config.go DefaultProbeConfig，
//   config_snapshot.go DefaultConfigSnapshot)：strategy full、sourcePoolLimit 65536、
//   sourceIPLimit 500、tcpPort 443、pingTimes 4、stage1 超时 1000ms、stage2 超时 1200ms、
//   traceURL 由测速 URL 派生 /cdn-cgi/trace、导出文件 result.csv。
// - CFIPConfig 默认值来自 CFIP README / v2.2 发布说明（用户 2026-12-09 指定以 CFIP 为准）：
//   domain 必填、delayMode 默认 w204、streams 1-16 默认 4、repeat 默认 1、threads 32、
//   排序并发强制 1、8s/200MB、timeout 1000ms（真实路径 5000ms）、
//   acceptableCodes [200,301,302,400,403,404]、speedMB 默认 50 上限 200、
//   上游 gvt1 n=0/1/2 或 u=dl。
// - 冲突处 CFIP 优先：下载时长 8s（上游为 4s）、单 IP 上限 200MB、流数默认 4
//   （上游 download_get_concurrency 默认 1）。
// - sourceHTTPTimeout=30：上游 source 解析域名查询单次超时 3s、累计预算 30s
//   （domain/sourceparse/sourceparse.go DefaultResolveDuration）；此处 30 取累计预算。
// - 范围变更 2（2026-12-09 16:27）：按最新范围，本文件只保留探测与导出配置，
//   不含任何推送/解析服务类配置，不留占位。

import Foundation

// MARK: - 顶层快照

/// cfst-gui-config-v2 配置快照根结构。
/// 与上游信封 { config_snapshot, saved_at, schema_version } 对应：
/// 本结构即 config_snapshot 的内容，信封由 Services 层负责。
public struct AppConfig: Codable, Sendable, Equatable {
    /// 配置 schema 版本，与上游 contracts.ConfigSchemaVersion 一致。
    public static let schemaVersion = "cfst-gui-config-v2"

    public var schema: String
    public var probe: ProbeConfig
    public var cfip: CFIPConfig
    public var export: ExportConfig
    /// GitHub 导出配置。内联默认值：合成 Decodable 对有默认值的属性用
    /// decodeIfPresent，旧配置文件缺 "github" 键时取默认值，不丢其他数据。
    public var github: GitHubConfig = GitHubConfig()

    public init(
        schema: String = AppConfig.schemaVersion,
        probe: ProbeConfig = ProbeConfig(),
        cfip: CFIPConfig = CFIPConfig(),
        export: ExportConfig = ExportConfig(),
        github: GitHubConfig = GitHubConfig()
    ) {
        self.schema = schema
        self.probe = probe
        self.cfip = cfip
        self.export = export
        self.github = github
    }

    public static func `default`() -> AppConfig { AppConfig() }

    /// 钳制各子配置的越界值（流数、speedMB 等），返回可用副本。
    public func normalized() -> AppConfig {
        AppConfig(schema: schema, probe: probe.normalized(), cfip: cfip.normalized(), export: export, github: github.normalized())
    }
}

// MARK: - ProbeConfig（上游 CFST-GUI）

/// 探测策略：full 全量（含下载测速）/ fast 仅延迟。
public enum ProbeStrategy: String, Codable, Sendable, CaseIterable {
    case full
    case fast
}

/// 上游 ProbeConfig 的 iOS 快照（只保留引擎需要的字段）。
/// 字段名与上游 JSON 键保持一致（snake_case 由 CodingKeys 映射）。
public struct ProbeConfig: Codable, Sendable, Equatable {
    /// 探测策略，默认 full。上游 DefaultProbeConfig Strategy = "full"。
    public var strategy: ProbeStrategy
    /// 单个输入源候选池默认上限。上游 DefaultSourcePoolLimit = 65536。
    public var sourcePoolLimit: Int
    /// 单个输入源 IP 数量默认上限。上游 DefaultConfigSnapshotSourceIPLimit = 500。
    public var sourceIPLimit: Int
    /// 输入源域名解析累计耗时预算（秒）。上游 DefaultResolveDuration = 30s。
    public var sourceHTTPTimeout: Int
    /// 全局测速端口。上游 DefaultProbeConfig TCPPort = 443。
    public var tcpPort: Int
    /// TCP 发包次数。上游 DefaultProbeConfig PingTimes = 4。
    public var pingTimes: Int
    /// TCP 建连超时（毫秒）。上游 Stage1TimeoutMS = 1000。
    public var tcpConnectTimeoutMs: Int
    /// 追踪超时（毫秒）。上游 Stage2TimeoutMS = 1200。
    public var traceTimeoutMs: Int
    /// 追踪 URL。上游默认由测速 URL 派生 /cdn-cgi/trace；此处固定为 Cloudflare 官方端点。
    public var traceURL: String
    /// 延迟上限（毫秒），超过则 verdict = delayExceeded。上游 MaxDelayMS 默认 9999。
    public var maxDelayMs: Int
    /// 最低下载速度（MB/s），低于则 verdict = speedInsufficient。上游 MinSpeedMB 默认 0（不过滤）。
    public var minSpeedMbps: Double
    /// 延迟采样是否跳过第一次（TCP 首包常偏高）。上游 SkipFirstLatency = true。
    public var skipFirstLatencySample: Bool

    public init(
        strategy: ProbeStrategy = .full,
        sourcePoolLimit: Int = 65536,
        sourceIPLimit: Int = 500,
        sourceHTTPTimeout: Int = 30,
        tcpPort: Int = 443,
        pingTimes: Int = 4,
        tcpConnectTimeoutMs: Int = 1000,
        traceTimeoutMs: Int = 1200,
        traceURL: String = "https://speed.cloudflare.com/cdn-cgi/trace",
        maxDelayMs: Int = 9999,
        minSpeedMbps: Double = 0,
        skipFirstLatencySample: Bool = true
    ) {
        self.strategy = strategy
        self.sourcePoolLimit = sourcePoolLimit
        self.sourceIPLimit = sourceIPLimit
        self.sourceHTTPTimeout = sourceHTTPTimeout
        self.tcpPort = tcpPort
        self.pingTimes = pingTimes
        self.tcpConnectTimeoutMs = tcpConnectTimeoutMs
        self.traceTimeoutMs = traceTimeoutMs
        self.traceURL = traceURL
        self.maxDelayMs = maxDelayMs
        self.minSpeedMbps = minSpeedMbps
        self.skipFirstLatencySample = skipFirstLatencySample
    }

    enum CodingKeys: String, CodingKey {
        case strategy
        case sourcePoolLimit = "source_pool_limit"
        case sourceIPLimit = "source_ip_limit"
        case sourceHTTPTimeout = "source_http_timeout"
        case tcpPort = "tcp_port"
        case pingTimes = "ping_times"
        case tcpConnectTimeoutMs = "tcp_connect_timeout_ms"
        case traceTimeoutMs = "trace_timeout_ms"
        case traceURL = "trace_url"
        case maxDelayMs = "max_delay_ms"
        case minSpeedMbps = "min_speed_mbps"
        case skipFirstLatencySample = "skip_first_latency_sample"
    }

    /// 钳制越界值：端口 1-65536、次数 ≥1、超时 >0、池上限 >0。
    public func normalized() -> ProbeConfig {
        var copy = self
        if copy.sourcePoolLimit <= 0 { copy.sourcePoolLimit = 65536 }
        if copy.sourceIPLimit <= 0 { copy.sourceIPLimit = 500 }
        if copy.sourceHTTPTimeout <= 0 { copy.sourceHTTPTimeout = 30 }
        if copy.tcpPort <= 0 || copy.tcpPort > 65535 { copy.tcpPort = 443 }
        if copy.pingTimes <= 0 { copy.pingTimes = 4 }
        if copy.tcpConnectTimeoutMs <= 0 { copy.tcpConnectTimeoutMs = 1000 }
        if copy.traceTimeoutMs <= 0 { copy.traceTimeoutMs = 1200 }
        if copy.maxDelayMs <= 0 { copy.maxDelayMs = 9999 }
        if copy.minSpeedMbps < 0 { copy.minSpeedMbps = 0 }
        if copy.traceURL.trimmingCharacters(in: .whitespaces).isEmpty {
            copy.traceURL = "https://speed.cloudflare.com/cdn-cgi/trace"
        }
        return copy
    }
}

// MARK: - CFIPConfig（CFIP 优先）

/// CFIP 延迟测量模式。默认 w204（热连接 generate_204）。
public enum CFIPDelayMode: String, Codable, Sendable, CaseIterable {
    /// 热连接：同一连接先预热一次，再测 /__gen204。CFIP 默认。
    case w204
    /// 纯 TCP 建连计时。
    case tcp
    /// TLS 握手计时。
    case tls
    /// 首字节时间（/cdn-cgi/trace）。
    case ttfb
}

/// CFIP /__speed 上游选择。对应 worker_endpoint.js 的 u / n 参数。
public enum CFIPUpstreamMode: String, Codable, Sendable, CaseIterable {
    /// gvt1 视频 CDN，第 1 个候选（?n=0）。
    case gvt1n0 = "gvt1-0"
    /// gvt1 视频 CDN，第 2 个候选（?n=1）。
    case gvt1n1 = "gvt1-1"
    /// gvt1 视频 CDN，第 3 个候选（?n=2）。
    case gvt1n2 = "gvt1-2"
    /// 静态 CDN dl.google.com（?u=dl）。
    case dl

    /// 429 轮换顺序：gvt1 n=0 → n=1 → n=2 → dl。
    public static let rotationOrder: [CFIPUpstreamMode] = [.gvt1n0, .gvt1n1, .gvt1n2, .dl]

    /// 拼到 /__speed 查询串上的参数（不含 mb/token）。
    public var queryItems: [URLQueryItem] {
        switch self {
        case .gvt1n0: return [URLQueryItem(name: "n", value: "0")]
        case .gvt1n1: return [URLQueryItem(name: "n", value: "1")]
        case .gvt1n2: return [URLQueryItem(name: "n", value: "2")]
        case .dl: return [URLQueryItem(name: "u", value: "dl")]
        }
    }

    /// 下一个轮换上游（429 时用）。
    public func nextInRotation() -> CFIPUpstreamMode {
        let order = Self.rotationOrder
        guard let index = order.firstIndex(of: self) else { return .gvt1n0 }
        return order[(index + 1) % order.count]
    }
}

/// CFIP 测速配置。domain 必填（空 domain 时引擎拒绝运行）。
/// 冲突处 CFIP 优先：downloadSeconds 8s（上游 4s）、maxMB 200MB、streams 默认 4（上游 1）。
public struct CFIPConfig: Codable, Sendable, Equatable {
    /// 待测域名（用户自有 Worker 域名），必填。空字符串视为未配置。
    public var domain: String
    /// 延迟测量模式，默认 w204。
    public var delayMode: CFIPDelayMode
    /// 并发下载流数，1-16，默认 4。
    public var streams: Int
    /// 每个 IP 的重复测量次数，取中位数；默认 1。
    public var repeatCount: Int
    /// 探测并发线程数，默认 32。
    public var threads: Int
    /// 排序并发，强制为 1（CFIP：排序模式线程数固定 1，串行排序）。
    public var sortingConcurrency: Int
    /// 每个 IP 的下载测量时长（秒），默认 8。CFIP 优先（上游为 4）。
    public var downloadSeconds: Int
    /// 每个 IP 的下载字节上限（MB），默认 200。CFIP 优先。
    public var maxMB: Int
    /// 超时（毫秒），默认 1000。
    public var timeoutMs: Int
    /// 真实路径超时（毫秒），默认 5000：对静态真实文件 URL
    ///（speed.cloudflare.com/__down、st.net24.de5.net/512m）用此超时。
    public var realPathTimeoutMs: Int
    /// 可接受的 HTTP 状态码，默认 [200,301,302,400,403,404]。
    public var acceptableCodes: [Int]
    /// /__speed 每次拉取的 MB 数，默认 50，上限 200（worker 端 mb=1-200）。
    public var speedMB: Int
    /// /__speed 上游选择，默认 gvt1 n=0。
    public var upstream: CFIPUpstreamMode
    /// /__speed 的 SPEED_TOKEN，可空；为空时不带 token 参数。
    public var speedToken: String?
    /// 无下载体（0 字节）时是否保留该行；false 时 verdict = noDownloadBody。
    public var allowNoDownloadBody: Bool
    /// 结果排序：按速度或延迟。
    public var sortBy: ProbeSortOrder

    public init(
        domain: String = "",
        delayMode: CFIPDelayMode = .w204,
        streams: Int = 4,
        repeatCount: Int = 1,
        threads: Int = 32,
        sortingConcurrency: Int = 1,
        downloadSeconds: Int = 8,
        maxMB: Int = 200,
        timeoutMs: Int = 1000,
        realPathTimeoutMs: Int = 5000,
        acceptableCodes: [Int] = [200, 301, 302, 400, 403, 404],
        speedMB: Int = 50,
        upstream: CFIPUpstreamMode = .gvt1n0,
        speedToken: String? = nil,
        allowNoDownloadBody: Bool = false,
        sortBy: ProbeSortOrder = .speed
    ) {
        self.domain = domain
        self.delayMode = delayMode
        self.streams = streams
        self.repeatCount = repeatCount
        self.threads = threads
        self.sortingConcurrency = sortingConcurrency
        self.downloadSeconds = downloadSeconds
        self.maxMB = maxMB
        self.timeoutMs = timeoutMs
        self.realPathTimeoutMs = realPathTimeoutMs
        self.acceptableCodes = acceptableCodes
        self.speedMB = speedMB
        self.upstream = upstream
        self.speedToken = speedToken
        self.allowNoDownloadBody = allowNoDownloadBody
        self.sortBy = sortBy
    }

    enum CodingKeys: String, CodingKey {
        case domain
        case delayMode = "delay_mode"
        case streams
        case repeatCount = "repeat_count"
        case threads
        case sortingConcurrency = "sorting_concurrency"
        case downloadSeconds = "download_seconds"
        case maxMB = "max_mb"
        case timeoutMs = "timeout_ms"
        case realPathTimeoutMs = "real_path_timeout_ms"
        case acceptableCodes = "acceptable_codes"
        case speedMB = "speed_mb"
        case upstream
        case speedToken = "speed_token"
        case allowNoDownloadBody = "allow_no_download_body"
        case sortBy = "sort_by"
    }

    /// domain 是否为可用域名（非空、含点、标签合法）。
    public var isDomainValid: Bool {
        SourceParser.isValidDomain(domain)
    }

    /// 钳制越界值；sortingConcurrency 强制写回 1。
    public func normalized() -> CFIPConfig {
        var copy = self
        copy.domain = domain.trimmingCharacters(in: .whitespaces).lowercased()
        copy.streams = min(16, max(1, streams))
        if copy.repeatCount < 1 { copy.repeatCount = 1 }
        if copy.threads < 1 { copy.threads = 32 }
        copy.sortingConcurrency = 1
        if copy.downloadSeconds < 1 { copy.downloadSeconds = 8 }
        if copy.maxMB < 1 { copy.maxMB = 200 }
        if copy.timeoutMs <= 0 { copy.timeoutMs = 1000 }
        if copy.realPathTimeoutMs <= 0 { copy.realPathTimeoutMs = 5000 }
        if copy.acceptableCodes.isEmpty { copy.acceptableCodes = [200, 301, 302, 400, 403, 404] }
        copy.speedMB = min(200, max(1, speedMB))
        return copy
    }
}

// MARK: - 导出

/// 结果导出配置。上游默认导出文件 result.csv（OutputFile = "result.csv"）。
public struct ExportConfig: Codable, Sendable, Equatable {
    /// 导出文件名，默认 result.csv。
    public var fileName: String

    public init(fileName: String = "result.csv") {
        self.fileName = fileName
    }

    enum CodingKeys: String, CodingKey {
        case fileName = "file_name"
    }
}

// MARK: - GitHub 导出

/// GitHub 导出配置（仓库/分支/取前 N 条）。PAT 不放这里，
/// 存 Keychain（KeychainItem.githubPAT），不进配置 JSON、不打日志。
/// 各字段均有内联默认值：合成 Decodable 对有默认值的属性用
/// decodeIfPresent，旧 github 字典缺字段时取默认值。
public struct GitHubConfig: Codable, Sendable, Equatable {
    /// 仓库 owner，默认 ""（未配置）。
    public var owner: String = ""
    /// 仓库名，默认 ""（未配置）。
    public var repo: String = ""
    /// 分支，默认 "main"。
    public var branch: String = "main"
    /// 导出取前 N 条，默认 20。
    public var topN: Int = 20

    public init(
        owner: String = "",
        repo: String = "",
        branch: String = "main",
        topN: Int = 20
    ) {
        self.owner = owner
        self.repo = repo
        self.branch = branch
        self.topN = topN
    }

    enum CodingKeys: String, CodingKey {
        case owner
        case repo
        case branch
        case topN = "top_n"
    }

    /// 钳制越界值：owner/repo 去空白、branch 为空回 "main"、topN < 1 回 20、> 100 钳为 100。
    public func normalized() -> GitHubConfig {
        var copy = self
        copy.owner = owner.trimmingCharacters(in: .whitespaces)
        copy.repo = repo.trimmingCharacters(in: .whitespaces)
        let branch = branch.trimmingCharacters(in: .whitespaces)
        copy.branch = branch.isEmpty ? "main" : branch
        if copy.topN < 1 {
            copy.topN = 20
        } else if copy.topN > 100 {
            copy.topN = 100
        }
        return copy
    }
}
