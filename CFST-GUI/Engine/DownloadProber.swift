// DownloadProber.swift
// CFST-GUI iOS — 多流聚合下载测速
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation），无第三方库。
//
// 方法（CFIP，冲突处 CFIP 优先）：
// - 每 IP 最多 8s / 200MB（取先到者）；重复次数取中位数；
// - streams 条并发 Range GET（1-16，默认 4）；
// - 测速 URL 优先 https://<domain>/__speed?mb=N（N 默认 50，上限 200，
//   对应 worker_endpoint.js：u=dl 或 n=0/1/2，token=SPEED_TOKEN）；
//   429 时轮换上游（gvt1 n=0 → n=1 → n=2 → dl）；
// - __speed 不可用时回落内置静态源：
//   https://speed.cloudflare.com/__down?bytes=99999999
//   （备用 https://st.net24.de5.net/512m）；
// - 速度 = 预热 1s 后收到的总字节 / 预热后耗时；
// - 超时 1000ms（静态真实路径 5000ms，见 realPathTimeoutMs 的注释）；
// - 可接受码校验（默认 [200,301,302,400,403,404]，206 分片响应亦接受）。
//
// 实现说明：
// - 不用 AsyncBytes 的逐字节迭代（50MB 量级太慢），用 URLSessionDataDelegate
//   按 Data 块累计；每流一个独立会话 + 代理。
// - Range 头会随请求发出；/__speed 的 Worker 端把 Range 透传给上游再截断到
//   mb 字节，响应未必是 206，速度仍按实际收到的字节计算。
// - 预热期内到达的数据块不计入速度（整块按到达时间归属，边界块有 1 块以内的误差）。

import Foundation
import Security

// MARK: - 错误与结果

public enum DownloadError: Error, Sendable {
    case timeout
    case unacceptableStatus(Int)
    case noData
    case invalidURL(String)
    case cancelled
}

public struct DownloadResult: Sendable {
    /// 中位数速度（MB/s）。
    public var mbps: Double
    /// 多次重复中的峰值速度（MB/s）。
    public var maxMbps: Double?
    /// 中位数那次收到的字节数（预热后）。
    public var bytes: Int64
    /// 中位数那次的耗时（毫秒，预热后）。
    public var durationMs: Double
    /// 中位数那次的上游标识（如 "gvt1-0" / "dl" / 主机名）。
    public var upstreamMode: String
    /// 实际执行的重复次数。
    public var attempts: Int

    public init(
        mbps: Double,
        maxMbps: Double? = nil,
        bytes: Int64 = 0,
        durationMs: Double = 0,
        upstreamMode: String = "",
        attempts: Int = 1
    ) {
        self.mbps = mbps
        self.maxMbps = maxMbps
        self.bytes = bytes
        self.durationMs = durationMs
        self.upstreamMode = upstreamMode
        self.attempts = attempts
    }
}

/// 单次尝试的结果（内部用）。
struct DownloadAttemptOutcome: Sendable {
    var mbps: Double
    var bytes: Int64
    var durationMs: Double
    var upstreamMode: String
}

// MARK: - 下载探测器

/// 多流下载探测器。仅持有不可变共享会话；每次测量的状态都在方法局部，
/// 故标记 @unchecked Sendable（跨 TaskGroup 任务共享调用）。
public final class DownloadProber: @unchecked Sendable {
    /// 内置静态测速源（上游 DefaultFileTestURLs）。
    public static let staticSpeedURLs = [
        "https://speed.cloudflare.com/__down?bytes=99999999",
        "https://st.net24.de5.net/512m",
    ]

    private let userAgent = "CFST-GUI-iOS/1.0"

    public init() {}

    // MARK: 入口

    /// 测量一个 IP 的下载速度：repeatCount 次取中位数。
    public func measure(
        ip: String,
        port: Int,
        domain: String,
        config: CFIPConfig
    ) async throws -> DownloadResult {
        let repeats = max(1, config.repeatCount)
        var outcomes: [DownloadAttemptOutcome] = []
        var lastError: Error?
        for _ in 0..<repeats {
            do {
                outcomes.append(try await attempt(ip: ip, port: port, domain: domain, config: config))
            } catch {
                lastError = error
            }
            if Task.isCancelled { throw DownloadError.cancelled }
        }
        guard !outcomes.isEmpty else {
            throw lastError ?? DownloadError.noData
        }
        let speeds = outcomes.map { $0.mbps }.sorted()
        let medianMbps = DownloadProber.median(speeds)
        let medianOutcome = outcomes.min(by: {
            abs($0.mbps - medianMbps) < abs($1.mbps - medianMbps)
        }) ?? outcomes[0]
        return DownloadResult(
            mbps: medianMbps,
            maxMbps: speeds.max(),
            bytes: medianOutcome.bytes,
            durationMs: medianOutcome.durationMs,
            upstreamMode: medianOutcome.upstreamMode,
            attempts: outcomes.count
        )
    }

    // MARK: 单次尝试：__speed 优先，静态源回落

    private func attempt(
        ip: String,
        port: Int,
        domain: String,
        config: CFIPConfig
    ) async throws -> DownloadAttemptOutcome {
        // 1) __speed，429 时轮换上游。
        var upstream = config.upstream
        var lastError: Error?
        for _ in 0..<CFIPUpstreamMode.rotationOrder.count {
            do {
                return try await attemptSpeedEndpoint(
                    ip: ip, port: port, domain: domain, config: config, upstream: upstream
                )
            } catch let error as DownloadError {
                lastError = error
                if case .unacceptableStatus(let code) = error, code == 429 {
                    upstream = upstream.nextInRotation()
                    continue
                }
                break
            } catch {
                lastError = error
                break
            }
        }
        // 2) 内置静态源依次回落。
        for urlString in Self.staticSpeedURLs {
            guard let url = URL(string: urlString) else { continue }
            do {
                return try await attemptStatic(url: url, config: config)
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError ?? DownloadError.noData
    }

    // MARK: __speed 端点

    private func attemptSpeedEndpoint(
        ip: String,
        port: Int,
        domain: String,
        config: CFIPConfig,
        upstream: CFIPUpstreamMode
    ) async throws -> DownloadAttemptOutcome {
        let host = ip.contains(":") ? "[\(ip)]" : ip
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port == 443 ? nil : port
        components.path = "/__speed"
        var items: [URLQueryItem] = [URLQueryItem(name: "mb", value: "\(config.speedMB)")]
        items.append(contentsOf: upstream.queryItems)
        if let token = config.speedToken, !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw DownloadError.invalidURL("/__speed")
        }
        var request = URLRequest(url: url)
        request.setValue(domain, forHTTPHeaderField: "Host")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        // 每流的目标字节：总目标 speedMB 均分；总量不超过 maxMB。
        // 注意：每流新建独立会话（见 runStreams），IP 直连的证书校验由流代理
        // 按 Host 头域名策略执行；此处不另建会话。
        let totalTarget = min(Int64(config.speedMB) * 1024 * 1024, Int64(config.maxMB) * 1024 * 1024)
        return try await runStreams(
            baseRequest: request,
            totalTargetBytes: totalTarget,
            config: config,
            timeoutMs: config.timeoutMs,
            upstreamMode: upstream.rawValue
        )
    }

    // MARK: 静态源

    private func attemptStatic(url: URL, config: CFIPConfig) async throws -> DownloadAttemptOutcome {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        // 静态真实路径：总量取 maxMB 与端点容量的较小者
        //（__down 端点最多 99,999,999 字节；512m 文件按 maxMB 截断）。
        let endpointCap: Int64 = url.path.contains("__down") ? 99_999_999 : Int64(config.maxMB) * 1024 * 1024
        let totalTarget = min(Int64(config.maxMB) * 1024 * 1024, endpointCap)
        return try await runStreams(
            baseRequest: request,
            totalTargetBytes: totalTarget,
            config: config,
            timeoutMs: config.realPathTimeoutMs,
            upstreamMode: url.host ?? url.absoluteString
        )
    }

    // MARK: 多流执行

    private func runStreams(
        baseRequest: URLRequest,
        totalTargetBytes: Int64,
        config: CFIPConfig,
        timeoutMs: Int,
        upstreamMode: String
    ) async throws -> DownloadAttemptOutcome {
        let streams = min(16, max(1, config.streams))
        let startedAt = Date()
        let warmupEnd = startedAt.addingTimeInterval(1)
        let deadline = startedAt.addingTimeInterval(TimeInterval(config.downloadSeconds))
        let chunk = max(1, totalTargetBytes / Int64(streams))

        let outcomes = try await withThrowingTaskGroup(of: StreamDownloadDelegate.Outcome.self) { group in
            for index in 0..<streams {
                let start = Int64(index) * chunk
                let end = index == streams - 1 ? totalTargetBytes - 1 : min((Int64(index) + 1) * chunk - 1, totalTargetBytes - 1)
                group.addTask {
                    var request = baseRequest
                    request.timeoutInterval = Double(timeoutMs) / 1000
                    request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                    let streamSessionConfig = URLSessionConfiguration.ephemeral
                    streamSessionConfig.tlsMinimumSupportedProtocolVersion = .TLSv12
                    // 每流独立会话 + 代理：data 回调按块累计；IP 直连的证书校验
                    // 由流代理按 Host 头域名策略执行（见 StreamDownloadDelegate）。
                    let delegate = StreamDownloadDelegate(
                        warmupEnd: warmupEnd,
                        byteCap: end - start + 1,
                        acceptableCodes: config.acceptableCodes,
                        upstreamMode: upstreamMode,
                        trustDomain: baseRequest.value(forHTTPHeaderField: "Host")
                    )
                    let streamSession = URLSession(
                        configuration: streamSessionConfig, delegate: delegate, delegateQueue: nil
                    )
                    defer { streamSession.invalidateAndCancel() }
                    return try await self.downloadOneStream(
                        session: streamSession, request: request,
                        delegate: delegate, deadline: deadline
                    )
                }
            }
            var collected: [StreamDownloadDelegate.Outcome] = []
            for try await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        let totalBytes = outcomes.reduce(Int64(0)) { $0 + $1.bytesAfterWarmup }
        guard totalBytes > 0 else { throw DownloadError.noData }
        let lastFinish = outcomes.map { $0.finishedAt }.max() ?? deadline
        let durationSeconds = max(0.001, lastFinish.timeIntervalSince(warmupEnd))
        let mbps = Double(totalBytes) * 8 / (durationSeconds * 1_000_000)
        return DownloadAttemptOutcome(
            mbps: mbps,
            bytes: totalBytes,
            durationMs: durationSeconds * 1000,
            upstreamMode: upstreamMode
        )
    }

    /// 单流：下载任务与截止时间竞速；到时取快照结算，不算失败。
    private func downloadOneStream(
        session: URLSession,
        request: URLRequest,
        delegate: StreamDownloadDelegate,
        deadline: Date
    ) async throws -> StreamDownloadDelegate.Outcome {
        try await withThrowingTaskGroup(of: StreamDownloadDelegate.Outcome.self) { group in
            group.addTask {
                try await delegate.run(session: session, request: request)
            }
            group.addTask {
                let seconds = max(0, deadline.timeIntervalSinceNow)
                try await Task.sleep(for: .seconds(seconds))
                return delegate.snapshot()
            }
            guard let first = try await group.next() else {
                throw DownloadError.timeout
            }
            group.cancelAll()
            return first
        }
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[middle]
        }
        return (sorted[middle - 1] + sorted[middle]) / 2
    }
}

// MARK: - 单流代理

/// 单流下载代理：按 Data 块累计，预热后字节才计入速度；
/// 到达 byteCap 或截止时结算。证书挑战：Host 头给出域名时按该域名策略评估，
/// 否则走系统默认处理（静态源直连域名）。
private final class StreamDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Outcome: Sendable {
        var bytesAfterWarmup: Int64
        var totalBytes: Int64
        var status: Int
        var upstreamMode: String
        var finishedAt: Date
    }

    private let warmupEnd: Date
    private let byteCap: Int64
    private let acceptableCodes: Set<Int>
    private let upstreamMode: String
    private let trustDomain: String?
    private let lock = NSLock()
    private var bytesAfterWarmup: Int64 = 0
    private var totalBytes: Int64 = 0
    private var status: Int = 0
    private var pendingError: Error?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Outcome, Error>?

    init(
        warmupEnd: Date,
        byteCap: Int64,
        acceptableCodes: [Int],
        upstreamMode: String,
        trustDomain: String?
    ) {
        self.warmupEnd = warmupEnd
        self.byteCap = byteCap
        self.acceptableCodes = Set(acceptableCodes)
        self.upstreamMode = upstreamMode
        self.trustDomain = trustDomain
    }

    func run(session: URLSession, request: URLRequest) async throws -> Outcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Outcome, Error>) in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                let task = session.dataTask(with: request)
                lock.lock()
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let task = task
            lock.unlock()
            task?.cancel()
        }
    }

    /// 当前累计快照（截止时间到时调用）。
    func snapshot() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        return Outcome(
            bytesAfterWarmup: bytesAfterWarmup,
            totalBytes: totalBytes,
            status: status,
            upstreamMode: upstreamMode,
            finishedAt: Date()
        )
    }

    private func finish(returning value: Outcome) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    private func finish(throwing error: Error) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    private func currentOutcome(finishedAt: Date = Date()) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        return Outcome(
            bytesAfterWarmup: bytesAfterWarmup,
            totalBytes: totalBytes,
            status: status,
            upstreamMode: upstreamMode,
            finishedAt: finishedAt
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let domain = trustDomain, !domain.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let policy = SecPolicyCreateSSL(true, domain as CFString)
        SecTrustSetPolicies(trust, policy)
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            pendingError = DownloadError.unacceptableStatus(-1)
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.lock()
        status = http.statusCode
        lock.unlock()
        // 206 分片响应亦接受；其余按 acceptableCodes 校验。
        if http.statusCode != 206, !acceptableCodes.contains(http.statusCode) {
            lock.lock()
            pendingError = DownloadError.unacceptableStatus(http.statusCode)
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        totalBytes += Int64(data.count)
        if Date() >= warmupEnd {
            bytesAfterWarmup += Int64(data.count)
        }
        let reachedCap = totalBytes >= byteCap
        lock.unlock()
        if reachedCap {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let pendingError = pendingError
        let totalBytes = totalBytes
        let byteCap = byteCap
        lock.unlock()
        if let pendingError {
            finish(throwing: pendingError)
            return
        }
        if let error = error as NSError? {
            // 到达 byteCap 后主动取消属于正常结束，按成功结算。
            if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled, totalBytes >= byteCap {
                finish(returning: currentOutcome())
                return
            }
            finish(throwing: error)
            return
        }
        finish(returning: currentOutcome())
    }
}
