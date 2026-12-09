// ProbeRow.swift
// CFST-GUI iOS — 探测结果模型
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架，无第三方库。全部类型 Codable + Sendable（ProbeEvent 除外：
// 它经 AsyncStream 传递，只需 Sendable）。
//
// 判定文案按 CFIP：先做 1034/域名服务检查（必须服务此域名），再测延迟、再测下载。
// 注意：原 brief 里写的 "tooFast" 不在 CFIP 判定文案中，未采用；
// 延迟下限（过快）上游也不做判定，故本枚举不设 tooFast。

import Foundation

// MARK: - 判定原因

/// 单个 IP 的最终判定。displayText 为界面/导出用的中文文案。
public enum ProbeVerdictReason: String, Codable, Sendable, CaseIterable {
    /// 通过全部过滤（延迟上限、速度下限、有下载体）。
    case ok
    /// 不服务此域名：/cdn-cgi/trace 或 /__gen204 未返回该域名的正常响应，
    /// 且不是 1034 拦截。
    case notServingDomain = "not_serving_domain"
    /// Cloudflare 1034：状态 403 或响应体含 "error code: 1034"。
    case zone1034
    /// 超时：TCP 建连 / TLS / 首字节 / 下载首包超过配置超时。
    case timeout
    /// 延迟超限：延迟高于 ProbeConfig.maxDelayMs。
    case delayExceeded = "delay_exceeded"
    /// 速度不足：下载速度低于 ProbeConfig.minSpeedMbps。
    case speedInsufficient = "speed_insufficient"
    /// 无下载体：下载字节为 0 且 CFIPConfig.allowNoDownloadBody 为 false。
    case noDownloadBody = "no_download_body"

    public var displayText: String {
        switch self {
        case .ok: return "通过"
        case .notServingDomain: return "不服务此域名"
        case .zone1034: return "1034"
        case .timeout: return "超时"
        case .delayExceeded: return "延迟超限"
        case .speedInsufficient: return "速度不足"
        case .noDownloadBody: return "无下载体"
        }
    }

    /// 是否计入通过数（仅 ok 通过）。
    public var isPassed: Bool { self == .ok }
}

// MARK: - 排序

/// 结果排序方式。
public enum ProbeSortOrder: String, Codable, Sendable, CaseIterable {
    /// 速度从高到低（速度相同时延迟从低到高）。
    case speed
    /// 延迟从低到高（延迟相同时速度从高到低）。
    case delay
}

// MARK: - 探测行

/// 一行探测结果。字段与上游 ProbeRow 对应
///（ip / colo / delayMs / downloadSpeedMb / received / test_port / traceDelayMs），
///另加 CFIP 判定原因与下载峰值。
public struct ProbeRow: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var ip: String
    /// 实际测速端口（来源指定端口或全局 tcpPort）。
    public var port: Int
    /// 机房代码，如 HKG；未取到时为 nil（上游以 "N/A" 表示，见注释）。
    public var colo: String?
    /// 国家/地区代码，如 HK；取自 /cdn-cgi/trace 的 loc= 字段，未取到为 nil。
    public var country: String?
    /// 域名服务检查 / 延迟探测的 HTTP 状态码。
    public var statusCode: Int?
    /// 延迟（毫秒），按 CFIPConfig.delayMode 测得；未测到为 nil。
    public var delayMs: Double?
    /// 平均下载速度（MB/s）；fast 策略不测下载时为 nil。
    public var downloadMbps: Double?
    /// 多次重复测量中的峰值速度（MB/s）。
    public var maxDownloadMbps: Double?
    /// 下载收到的字节数。
    public var receivedBytes: Int64
    /// 判定原因。
    public var verdict: ProbeVerdictReason
    /// 追踪延迟（毫秒，/cdn-cgi/trace 首字节）；未测到为 nil。
    public var traceLatencyMs: Double?
    /// TCP 建连延迟（毫秒）；未测到为 nil。
    public var tcpLatencyMs: Double?
    /// 丢包率 0-1；TCP 探测不统计丢包时为 nil。
    public var lossRate: Double?
    /// 备注（如 1034/回落 TLS/上游轮换等说明）。
    public var note: String?

    public init(
        id: UUID = UUID(),
        ip: String,
        port: Int,
        colo: String? = nil,
        country: String? = nil,
        statusCode: Int? = nil,
        delayMs: Double? = nil,
        downloadMbps: Double? = nil,
        maxDownloadMbps: Double? = nil,
        receivedBytes: Int64 = 0,
        verdict: ProbeVerdictReason = .timeout,
        traceLatencyMs: Double? = nil,
        tcpLatencyMs: Double? = nil,
        lossRate: Double? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.ip = ip
        self.port = port
        self.colo = colo
        self.country = country
        self.statusCode = statusCode
        self.delayMs = delayMs
        self.downloadMbps = downloadMbps
        self.maxDownloadMbps = maxDownloadMbps
        self.receivedBytes = receivedBytes
        self.verdict = verdict
        self.traceLatencyMs = traceLatencyMs
        self.tcpLatencyMs = tcpLatencyMs
        self.lossRate = lossRate
        self.note = note
    }

    /// "ip:port" 形式（IPv6 加方括号），用于重测与去重。
    public var address: String {
        ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
    }
}

// MARK: - 汇总

/// 一轮探测的汇总。bestIP/bestSpeedMbps 只取通过的行（0 通过时为 nil，
/// 不再把未通过的首行当最优）；averageDelayMs 只平均有延迟的行。
public struct ProbeSummary: Codable, Sendable, Equatable {
    public var total: Int
    public var passed: Int
    public var failed: Int
    public var skipped: Int
    public var bestIP: String?
    public var bestSpeedMbps: Double?
    public var averageDelayMs: Double?

    public init(
        total: Int = 0,
        passed: Int = 0,
        failed: Int = 0,
        skipped: Int = 0,
        bestIP: String? = nil,
        bestSpeedMbps: Double? = nil,
        averageDelayMs: Double? = nil
    ) {
        self.total = total
        self.passed = passed
        self.failed = failed
        self.skipped = skipped
        self.bestIP = bestIP
        self.bestSpeedMbps = bestSpeedMbps
        self.averageDelayMs = averageDelayMs
    }

    /// 从已排序的行计算汇总。cancelled 不计失败，计入 skipped。
    public static func summarize(sortedRows: [ProbeRow], total: Int, skipped: Int = 0) -> ProbeSummary {
        let passed = sortedRows.filter { $0.verdict.isPassed }.count
        let delays = sortedRows.compactMap { $0.delayMs }
        let average = delays.isEmpty ? nil : delays.reduce(0, +) / Double(delays.count)
        let bestPassed = sortedRows.first { $0.verdict.isPassed }
        return ProbeSummary(
            total: total,
            passed: passed,
            failed: max(0, total - passed - skipped),
            skipped: skipped,
            bestIP: bestPassed?.ip,
            bestSpeedMbps: bestPassed?.downloadMbps,
            averageDelayMs: average
        )
    }
}

// MARK: - 进度事件

/// 探测阶段（不含上游 Stage2 Trace 独立阶段：COLO 直接从
/// CF-Ray / /cdn-cgi/trace 响应解析，见 LatencyProber）。
public enum ProbeStage: String, Codable, Sendable, CaseIterable {
    case checkingDomain = "checking_domain"
    case latency
    case download
    case filtering
    case done
}

/// 引擎经 AsyncStream 发出的进度事件。failed 只带 message 字符串，
/// 不带 Error（Error 不满足 Sendable/Codable 的跨任务传递要求）。
public enum ProbeEvent: Sendable {
    case progress(completed: Int, total: Int)
    case stage(ProbeStage, address: String?)
    case speed(address: String, mbps: Double)
    case rowCompleted(ProbeRow)
    case completed(rows: [ProbeRow], summary: ProbeSummary)
    case failed(message: String)
    case cancelled
}

// MARK: - 输入源

/// IP 族模式（来源档案用）。
public enum SourceIPMode: String, Codable, Sendable, CaseIterable {
    case v4
    case v6
    case both
}

/// COLO 过滤模式：allow 白名单 / deny 黑名单。
public enum ColoFilterMode: String, Codable, Sendable, CaseIterable {
    case allow
    case deny
}

/// 一个待测地址。port 为 nil 时用 ProbeConfig.tcpPort。
public struct SourceEntry: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var ip: String
    public var port: Int?
    /// 来源：file / url / manual / share / builtin:cloudflare-v4 / builtin:cloudflare-v6。
    public var origin: String?

    public init(id: UUID = UUID(), ip: String, port: Int? = nil, origin: String? = nil) {
        self.id = id
        self.ip = ip
        self.port = port
        self.origin = origin
    }

    /// 去重键：ip + 生效端口。
    public func dedupKey(defaultPort: Int) -> String {
        "\(ip)#\(port ?? defaultPort)"
    }

    /// "ip:port" 形式（IPv6 加方括号）。
    public func address(defaultPort: Int) -> String {
        let p = port ?? defaultPort
        return ip.contains(":") ? "[\(ip)]:\(p)" : "\(ip):\(p)"
    }
}

// MARK: - 来源档案

/// 来源档案（SourceProfile）。与上游 source_profiles 对应。
public struct SourceProfile: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var ipMode: SourceIPMode
    /// COLO 过滤值（如 "HKG,SIN"），nil 表示不过滤。
    public var coloFilter: String?
    public var coloFilterMode: ColoFilterMode
    public var sources: [SourceEntry]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        ipMode: SourceIPMode = .both,
        coloFilter: String? = nil,
        coloFilterMode: ColoFilterMode = .allow,
        sources: [SourceEntry] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.ipMode = ipMode
        self.coloFilter = coloFilter
        self.coloFilterMode = coloFilterMode
        self.sources = sources
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - 历史记录

/// 历史记录行。字段与上游 history.Records 对应。
/// 保留策略（30 天 / 12000 条上限）由 Services 层执行，这里只定义结构。
public struct HistoryRecord: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    /// "ip:port"。
    public var address: String
    /// 所属批次 ID。
    public var batchId: String
    public var colo: String?
    public var downloadMbps: Double?
    public var maxDownloadMbps: Double?
    public var sourcePort: Int?
    /// 阶段状态，如 "passed" / "zone1034" / "timeout"（与 ProbeVerdictReason.rawValue 对应）。
    public var stageStatus: String
    public var tcpLatencyMs: Double?
    public var testPort: Int
    public var timestamp: Date
    public var traceLatencyMs: Double?

    public init(
        id: UUID = UUID(),
        address: String,
        batchId: String,
        colo: String? = nil,
        downloadMbps: Double? = nil,
        maxDownloadMbps: Double? = nil,
        sourcePort: Int? = nil,
        stageStatus: String,
        tcpLatencyMs: Double? = nil,
        testPort: Int,
        timestamp: Date = Date(),
        traceLatencyMs: Double? = nil
    ) {
        self.id = id
        self.address = address
        self.batchId = batchId
        self.colo = colo
        self.downloadMbps = downloadMbps
        self.maxDownloadMbps = maxDownloadMbps
        self.sourcePort = sourcePort
        self.stageStatus = stageStatus
        self.tcpLatencyMs = tcpLatencyMs
        self.testPort = testPort
        self.timestamp = timestamp
        self.traceLatencyMs = traceLatencyMs
    }

    /// 从一行探测结果生成历史记录。
    public init(row: ProbeRow, batchId: String, timestamp: Date = Date()) {
        self.init(
            address: row.address,
            batchId: batchId,
            colo: row.colo,
            downloadMbps: row.downloadMbps,
            maxDownloadMbps: row.maxDownloadMbps,
            sourcePort: row.port,
            stageStatus: row.verdict.rawValue,
            tcpLatencyMs: row.tcpLatencyMs,
            testPort: row.port,
            timestamp: timestamp,
            traceLatencyMs: row.traceLatencyMs
        )
    }
}
