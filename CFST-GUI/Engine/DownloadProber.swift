// DownloadProber.swift
// CFST-GUI iOS — 多流聚合下载测速
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation），无第三方库。
//
// 方法（CFIP，冲突处 CFIP 优先）：
// - 每 IP 最多 5s / 20MB（取先到者）；重复次数取中位数；
// - streams 条并发 Range GET（1-16，默认 1）；
// - 测速 URL 优先 https://<domain>/__speed?mb=N（N 默认 10，上限 200，
//   对应 worker_endpoint.js：u=dl 或 n=0/1/2，token=SPEED_TOKEN）；
//   429 时轮换上游（gvt1 n=0 → n=1 → n=2 → dl）；
// - __speed 不可用时回落内置静态源：
//   https://speed.cloudflare.com/__down?bytes=99999999
//   （备用 https://st.net24.de5.net/512m）；
// - 速度 = 预热 1s 后收到的总字节 / 预热后耗时；
// - 超时 1000ms（静态真实路径 5000ms，见 realPathTimeoutMs 的注释）；
// - 可接受码校验（默认 [200,301,302,400,403,404]，206 分片响应亦接受）。
//
// SNI 说明（2026-12-10，用户指出 __gen204 应走 IP + 域名后查实，
// 03:49 用户纠正：三种模式都超时，tcp/tls 能通的说法不对）：
// 之前 __speed / __gen204 都走 URLSession，URL host 是 IP，域名只在 Host 头。
// URLSession 的 TLS SNI 取自 URL host（IP），Host 头改不了 SNI；
// 只有 NWConnection 的 sec_protocol_options_set_tls_server_name 能真设 SNI。
// 另外第 ① 步域名检查挡在所有延迟模式前面：旧版里 checkServesDomain
// 先超时，第 ② 步 tcp/tls 根本没跑到，所以三种模式全显示超时，
// 不能从那三张超时图推出 tcp/tls 本身通不通。
// 所以 __speed 也改走 NWConnection + TLS（SNI=域名）+ 手写 HTTP/1.1，
// 静态源同样先解析成 IP 再走 NW（SNI=域名），否则 URLSession 测的是
// 本机到静态源的速度，与候选 IP 无关（见 attemptStatic）。

import Foundation
import Network
import Security

// MARK: - 错误与结果

public enum DownloadError: Error, Sendable {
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

/// 多流下载探测器。持有可变共享状态 bypassProxy（ProbeEngine 每轮设置，
/// TaskGroup 子任务只读）；其余状态都在方法局部，
/// 故标记 @unchecked Sendable（跨 TaskGroup 任务共享调用）。
public final class DownloadProber: @unchecked Sendable {
    /// 绕过代理直连（ProbeConfig.bypassProxy，ProbeEngine 每轮设置）。
    public var bypassProxy = true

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
            } catch let error as CancellationError {
                // 取消立即向上传，不进静态回落。
                throw error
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
            } catch let error as CancellationError {
                throw error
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
            upstreamMode: upstream.rawValue,
            nwTarget: (ip: ip, port: port, domain: domain)
        )
    }

    // MARK: 静态源

    /// 静态源回落：先把域名解析成 IP，再走 NW 直连（SNI=域名），
    /// 与 __speed 同一路。直接 URLSession 测的是本机到静态源的速度，
    /// 与候选 IP 无关，不能记到该 IP 名下；NW 路径同时受 bypassProxy 约束。
    /// 解析失败（DoH + 系统 DNS 都失败）时抛错，不回落 URLSession。
    private func attemptStatic(url: URL, config: CFIPConfig) async throws -> DownloadAttemptOutcome {
        guard let host = url.host, !host.isEmpty else {
            throw DownloadError.invalidURL(url.absoluteString)
        }
        let resolved = try await DoHService.shared.resolve(hostname: host)
        guard let ip = resolved.firstAddress else { throw DownloadError.noData }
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
            upstreamMode: url.host ?? url.absoluteString,
            nwTarget: (ip: ip, port: 443, domain: host)
        )
    }

    // MARK: 多流执行

    private func runStreams(
        baseRequest: URLRequest,
        totalTargetBytes: Int64,
        config: CFIPConfig,
        timeoutMs: Int,
        upstreamMode: String,
        nwTarget: (ip: String, port: Int, domain: String)?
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
                    // IP 直连（__speed 与静态源回落）：走 NW + TLS（SNI=域名），
                    // 见文件头；nwTarget 为 nil 时才走 URLSession（现无调用方传 nil）。
                    if let nwTarget, let url = baseRequest.url {
                        let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
                        return try await self.downloadOneStreamNW(
                            ip: nwTarget.ip, port: nwTarget.port, domain: nwTarget.domain,
                            pathAndQuery: pathAndQuery,
                            range: "bytes=\(start)-\(end)",
                            byteCap: end - start + 1,
                            warmupEnd: warmupEnd, deadline: deadline,
                            acceptableCodes: config.acceptableCodes,
                            upstreamMode: upstreamMode
                        )
                    }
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
            // 组内恒有 2 个任务，next() 不可能返回 nil；nil 时按截止快照结算。
            guard let first = try await group.next() else {
                return delegate.snapshot()
            }
            group.cancelAll()
            return first
        }
    }

    /// 单流（NW）：下载任务与截止时间竞速；到时取快照结算，不算失败。
    private func downloadOneStreamNW(
        ip: String, port: Int, domain: String, pathAndQuery: String, range: String,
        byteCap: Int64, warmupEnd: Date, deadline: Date,
        acceptableCodes: [Int], upstreamMode: String
    ) async throws -> StreamDownloadDelegate.Outcome {
        let state = NWDownloadState(
            warmupEnd: warmupEnd, byteCap: byteCap,
            acceptableCodes: acceptableCodes, upstreamMode: upstreamMode
        )
        return try await withThrowingTaskGroup(of: StreamDownloadDelegate.Outcome.self) { group in
            group.addTask {
                try await self.downloadNWOnce(
                    ip: ip, port: port, domain: domain, pathAndQuery: pathAndQuery,
                    range: range, state: state
                )
            }
            group.addTask {
                let seconds = max(0, deadline.timeIntervalSinceNow)
                try await Task.sleep(for: .seconds(seconds))
                return state.snapshot()
            }
            // 组内恒有 2 个任务，next() 不可能返回 nil；nil 时按截止快照结算。
            guard let first = try await group.next() else {
                return state.snapshot()
            }
            group.cancelAll()
            return first
        }
    }

    /// NW 单流下载：NWConnection + TLS（SNI=域名，不校验证书），手写 HTTP/1.1，
    /// Range 分片，body 按块累计，预热后字节才计入速度。
    /// chunked 响应不按帧拆 body：帧头只有每块几字节，相对 20MB 可忽略。
    private func downloadNWOnce(
        ip: String, port: Int, domain: String, pathAndQuery: String,
        range: String, state: NWDownloadState
    ) async throws -> StreamDownloadDelegate.Outcome {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw DownloadError.invalidURL("port \(port)")
        }
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(
            tlsOptions.securityProtocolOptions, .TLSv12
        )
        // 钉死 ALPN 为 http/1.1（与 LatencyProber 同理：手写 HTTP/1.1 解析器）。
        "http/1.1".withCString { cString in
            sec_protocol_options_add_tls_application_protocol(
                tlsOptions.securityProtocolOptions, cString
            )
        }
        domain.withCString { cString in
            sec_protocol_options_set_tls_server_name(
                tlsOptions.securityProtocolOptions, cString
            )
        }
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, complete in complete(true) },
            .main
        )
        let parameters = NWParameters(tls: tlsOptions)
        if bypassProxy { NetworkBypass.apply(to: parameters) }
        let box = NWDownloadConnectionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce<StreamDownloadDelegate.Outcome>(continuation)
                state.setContinuation(once)
                let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: parameters)
                box.store(connection)
                connection.stateUpdateHandler = { connState in
                    switch connState {
                    case .ready:
                        let request = "GET \(pathAndQuery) HTTP/1.1\r\nHost: \(domain)\r\nUser-Agent: \(self.userAgent)\r\nRange: \(range)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                            if let error {
                                state.finish(throwing: DownloadError.invalidURL(error.localizedDescription))
                                connection.cancel()
                                return
                            }
                            state.receive(connection: connection)
                        })
                    case .failed(let error):
                        state.finish(throwing: DownloadError.invalidURL(error.localizedDescription))
                        connection.cancel()
                    case .cancelled:
                        state.finish(throwing: DownloadError.cancelled)
                    default:
                        break
                    }
                }
                connection.start(queue: .global(qos: .userInitiated))
            }
        } onCancel: {
            box.cancel()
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

// MARK: - NW 单流下载状态

/// NW 连接句柄盒：取消时可从 onCancel 闭包里取消连接（与 LatencyProber 同写法）。
private final class NWDownloadConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NWConnection?

    func store(_ connection: NWConnection) {
        lock.lock()
        self.connection = connection
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let connection = self.connection
        lock.unlock()
        connection?.cancel()
    }
}

/// NW 单流下载状态：攒头部、按块累计 body，预热后字节才计入速度；
/// 到达 byteCap 或服务端关连接时结算。
private final class NWDownloadState: @unchecked Sendable {
    private let warmupEnd: Date
    private let byteCap: Int64
    private let acceptableCodes: Set<Int>
    private let upstreamMode: String
    private let lock = NSLock()
    private var headerBuffer = Data()
    private var headersParsed = false
    private var status = 0
    private var contentLength: Int64?
    private var bodyBytes: Int64 = 0
    private var bytesAfterWarmup: Int64 = 0
    private var totalBytes: Int64 = 0
    private var continuation: ResumeOnce<StreamDownloadDelegate.Outcome>?
    private var finished = false

    init(warmupEnd: Date, byteCap: Int64, acceptableCodes: [Int], upstreamMode: String) {
        self.warmupEnd = warmupEnd
        self.byteCap = byteCap
        self.acceptableCodes = Set(acceptableCodes)
        self.upstreamMode = upstreamMode
    }

    func setContinuation(_ once: ResumeOnce<StreamDownloadDelegate.Outcome>) {
        lock.lock()
        self.continuation = once
        lock.unlock()
    }

    func snapshot() -> StreamDownloadDelegate.Outcome {
        lock.lock()
        defer { lock.unlock() }
        return StreamDownloadDelegate.Outcome(
            bytesAfterWarmup: bytesAfterWarmup, totalBytes: totalBytes,
            status: status, upstreamMode: upstreamMode, finishedAt: Date()
        )
    }

    private func currentOutcome() -> StreamDownloadDelegate.Outcome {
        lock.lock()
        defer { lock.unlock() }
        return StreamDownloadDelegate.Outcome(
            bytesAfterWarmup: bytesAfterWarmup, totalBytes: totalBytes,
            status: status, upstreamMode: upstreamMode, finishedAt: Date()
        )
    }

    func finish(returning value: StreamDownloadDelegate.Outcome) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func finish(throwing error: Error) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    func receive(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.finish(throwing: DownloadError.invalidURL(error.localizedDescription))
                connection.cancel()
                return
            }
            guard let data, !data.isEmpty else {
                if isComplete { self.finish(returning: self.currentOutcome()) }
                else { self.receive(connection: connection) }
                return
            }
            // 先攒头部，头部完整后其余按 body 计。
            var bodyChunk = data
            lock.lock()
            if !headersParsed {
                headerBuffer.append(data)
                if let headerEnd = headerBuffer.range(of: Data("\r\n\r\n".utf8)) {
                    let headerText = String(data: headerBuffer[headerBuffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                    let lines = headerText.components(separatedBy: "\r\n")
                    let parts = lines.first?.split(separator: " ") ?? []
                    status = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
                    for line in lines.dropFirst() {
                        guard let colon = line.firstIndex(of: ":") else { continue }
                        let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if key == "content-length" {
                            contentLength = Int64(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                        }
                    }
                    headersParsed = true
                    bodyChunk = Data(headerBuffer[headerEnd.upperBound...])
                    headerBuffer.removeAll()
                } else {
                    lock.unlock()
                    if isComplete { self.finish(returning: self.currentOutcome()) }
                    else { self.receive(connection: connection) }
                    return
                }
            }
            lock.unlock()
            if status != 206, !acceptableCodes.contains(status) {
                self.finish(throwing: DownloadError.unacceptableStatus(status))
                connection.cancel()
                return
            }
            lock.lock()
            bodyBytes += Int64(bodyChunk.count)
            totalBytes += Int64(bodyChunk.count)
            if Date() >= warmupEnd {
                bytesAfterWarmup += Int64(bodyChunk.count)
            }
            let reachedCap = totalBytes >= byteCap
                || (contentLength.map { bodyBytes >= $0 } ?? false)
            lock.unlock()
            if reachedCap {
                self.finish(returning: self.currentOutcome())
                connection.cancel()
                return
            }
            if isComplete {
                self.finish(returning: self.currentOutcome())
                connection.cancel()
                return
            }
            self.receive(connection: connection)
        }
    }
}

// MARK: - 单流代理

/// 单流下载代理：按 Data 块累计，预热后字节才计入速度；
/// 到达 byteCap 或截止时结算。证书挑战：IP 直连（Host 头给出域名）时不校验证书链，
/// 直接接受（上游默认 verify_tls_certificate=false）；否则走系统默认处理（静态源直连域名）。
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
              let trustDomain, !trustDomain.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // IP 直连（trustDomain 即 Host 头域名）：不校验证书链，直接接受。
        completionHandler(.useCredential, URLCredential(trust: trust))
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
