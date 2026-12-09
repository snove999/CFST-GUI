// LatencyProber.swift
// CFST-GUI iOS — 延迟探测（TCP / TLS / TTFB / generate_204）
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation, Network, Security），无第三方库。
//
// 证书校验说明（重要，2026-12-10 改回上游默认）：
// - 对 IP 字面量直连时不校验证书链（上游 CFST-GUI 默认 verify_tls_certificate=false；
//   CloudflareST / CFIP 拨 IP 同样不校验，只测握手与 HTTP 响应）。
// - SNI 说明（2026-12-10 03:42，用户指出 __gen204 应走 IP + 域名后查实）：
//   之前 __gen204 / trace 走 URLSession，URL 是 https://IP:port/__gen204，
//   只在 Host 头里放域名。URLSession 的 TLS SNI 取自 URL 的 host（即 IP 字面量），
//   Host 头改不了 SNI；IPTrustDelegate 存了 sniDomain 却从没用来设 SNI。
//   只有 NWConnection 的 sec_protocol_options_set_tls_server_name 能真设 SNI。
//   反代 / SNI 路由的服务器（DMIT 等）按 SNI 选上游，SNI=IP 时不知道要转给
//   wks.snove.us.ci，于是 HTTP 不回、连接挂起，第 ① 步在 1200ms 内拿不到
//   204 就判超时。Loon 能通正是因为它把 SNI 设成了域名。
//   所以 __gen204 / trace / TTFB 改走 NWConnection + TLS（SNI=域名）+
//   手写 HTTP/1.1，不再用 URLSession 直连 IP。DownloadProber 的 /__speed
//   同病，2026-12-10 03:49 一并改走 NW（见 DownloadProber.swift）。
//   另：2026-12-10 03:49 用户纠正，三种模式都超时——第 ① 步域名检查
//   挡在所有延迟模式前面，旧版里 checkServesDomain 先超时，第 ② 步
//   tcp/tls 根本没跑到，不能从超时图推出 tcp/tls 本身通不通。

import Foundation
import Network
import Security

// MARK: - 错误与结果

public enum LatencyError: Error, Sendable {
    case timeout
    case connectionFailed(String)
    case tlsFailed(String)
    case httpFailed(Int)
    case zone1034
    case invalidInput(String)
    case cancelled
}

public struct LatencyResult: Sendable {
    public var mode: CFIPDelayMode
    /// 延迟（毫秒）。
    public var delayMs: Double
    public var colo: String?
    public var country: String?
    public var statusCode: Int?
    /// /__gen204 端点缺失（响应头无 X-G204-Status）时为 true，
    /// 此时 delayMs 为回落的 TLS 握手耗时。
    public var endpointMissing: Bool
    /// 追踪延迟（毫秒，仅 ttfb / trace 路径有值）。
    public var traceLatencyMs: Double?
    /// TCP 建连延迟（毫秒，仅 tcp 模式及 w204 回落时有值）。
    public var tcpLatencyMs: Double?

    public init(
        mode: CFIPDelayMode,
        delayMs: Double,
        colo: String? = nil,
        country: String? = nil,
        statusCode: Int? = nil,
        endpointMissing: Bool = false,
        traceLatencyMs: Double? = nil,
        tcpLatencyMs: Double? = nil
    ) {
        self.mode = mode
        self.delayMs = delayMs
        self.colo = colo
        self.country = country
        self.statusCode = statusCode
        self.endpointMissing = endpointMissing
        self.traceLatencyMs = traceLatencyMs
        self.tcpLatencyMs = tcpLatencyMs
    }
}

/// 域名服务检查结果：1034 判定在此完成（CFIP 流程第 1 步）。
public struct DomainCheckResult: Sendable {
    /// 该 IP 是否服务此域名。
    public var servesDomain: Bool
    /// 是否为 Cloudflare 1034 拦截。
    public var isZone1034: Bool
    public var statusCode: Int?
    public var colo: String?
    public var country: String?

    public init(
        servesDomain: Bool,
        isZone1034: Bool = false,
        statusCode: Int? = nil,
        colo: String? = nil,
        country: String? = nil
    ) {
        self.servesDomain = servesDomain
        self.isZone1034 = isZone1034
        self.statusCode = statusCode
        self.colo = colo
        self.country = country
    }
}

// MARK: - 超时工具

/// 带超时的竞速执行：操作与睡眠任务先完成者胜出，其余取消。
/// 超时抛 LatencyError.timeout；操作自身的错误原样抛出。
public func withProbeTimeout<T: Sendable>(
    seconds: Double,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw LatencyError.timeout
        }
        guard let first = try await group.next() else {
            throw LatencyError.timeout
        }
        group.cancelAll()
        return first
    }
}

// MARK: - 一次性恢复盒（NW 回调可能多线程触发）

final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(throwing: error)
    }
}

// MARK: - NW 连接句柄盒（取消时可从 onCancel 闭包里取消连接）

/// NWConnection 的 Sendable 盒：连接在 continuation 闭包内创建后存入；
/// withTaskCancellationHandler 的 onCancel 经盒取消连接，使
/// withCheckedThrowingContinuation 在超时/取消时能真正退出，
/// 而不是等 NW 内部超时（黑洞 IP 会拖几十秒，1000ms 超时失效）。
private final class NWConnectionBox: @unchecked Sendable {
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

// MARK: - NW 直连 HTTP（SNI=域名）

/// NW 直连 HTTP 响应：状态码、响应头（小写键）、body、首字节耗时。
public struct NWHTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public var firstByteMs: Double?
}

/// NW 接收状态：攒数据、记首字节、头部完整或 body 够 Content-Length 即结算。
private final class NWHTTPReceiveState: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var firstByteMs: Double?
    private let start: Date
    private let once: ResumeOnce<NWHTTPResponse>
    private var finished = false

    init(start: Date, once: ResumeOnce<NWHTTPResponse>) {
        self.start = start
        self.once = once
    }

    func receive(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.lock.lock()
            if let data, !data.isEmpty {
                if self.firstByteMs == nil {
                    self.firstByteMs = Date().timeIntervalSince(self.start) * 1000
                }
                self.buffer.append(data)
            }
            let bufferCopy = self.buffer
            let firstByteMs = self.firstByteMs
            self.lock.unlock()
            if let error {
                self.finish(throwing: LatencyError.connectionFailed(error.localizedDescription))
                connection.cancel()
                return
            }
            if let parsed = NWHTTPReceiveState.parse(bufferCopy, firstByteMs: firstByteMs) {
                self.finish(returning: parsed)
                connection.cancel()
                return
            }
            if isComplete {
                // 服务端关连接才结算：头部完整时以最终解析为准
                //（无 Content-Length 的非 204 响应，body 即关连接前收到的全部，
                // 不再报 HTTP -1）；头部始终不完整才按 HTTP 失败算。
                if let parsed = NWHTTPReceiveState.parse(bufferCopy, firstByteMs: firstByteMs, final: true) {
                    self.finish(returning: parsed)
                } else {
                    self.finish(throwing: LatencyError.httpFailed(-1))
                }
                connection.cancel()
                return
            }
            self.receive(connection: connection)
        }
    }

    /// 头部完整即解析；204 或 body 已达 Content-Length 时可提前结算，
    /// 不等服务端关连接。chunked 响应不按帧拆 body：__gen204 / trace
    /// 只读状态码、响应头与 colo=/loc= 行，帧头不影响判定。
    /// final=true（连接已关）：头部完整但无 Content-Length 的非 204 响应，
    /// body 即已收到的全部，直接结算，不再等长度。
    static func parse(_ buffer: Data, firstByteMs: Double?, final: Bool = false) -> NWHTTPResponse? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = buffer[buffer.startIndex..<headerEnd.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let body = Data(buffer[headerEnd.upperBound...])
        if status == 204 { return NWHTTPResponse(status: status, headers: headers, body: body, firstByteMs: firstByteMs) }
        if let lengthString = headers["content-length"], let length = Int(lengthString) {
            guard body.count >= length else { return nil }
            return NWHTTPResponse(status: status, headers: headers, body: Data(body.prefix(length)), firstByteMs: firstByteMs)
        }
        if final { return NWHTTPResponse(status: status, headers: headers, body: body, firstByteMs: firstByteMs) }
        return nil
    }

    func finish(returning value: NWHTTPResponse) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        once.resume(returning: value)
    }

    func finish(throwing error: Error) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        once.resume(throwing: error)
    }
}

// MARK: - 延迟探测器

/// 延迟探测器。持有可变共享状态 bypassProxy（ProbeEngine 每轮设置，
/// TaskGroup 子任务只读）；其余状态都在方法局部，
/// 故标记 @unchecked Sendable（跨 TaskGroup 任务共享调用）。
public final class LatencyProber: @unchecked Sendable {
    /// 绕过代理直连（ProbeConfig.bypassProxy，ProbeEngine 每轮设置）。
    public var bypassProxy = true

    private let userAgent = "CFST-GUI-iOS/1.0"

    public init() {}

    /// 对 IP 发一次 HTTPS GET：NWConnection + TLS，SNI=域名（见文件头 SNI 说明），
    /// 不校验证书链，手写 HTTP/1.1，Host 头=域名。
    /// 即 https://IP:port/path，TLS SNI 与 Host 都是域名——用户 03:42 指出的做法。
    private func fetchViaNW(
        ip: String, port: Int, domain: String, path: String, timeoutMs: Int
    ) async throws -> NWHTTPResponse {
        try await withProbeTimeout(seconds: Double(timeoutMs) / 1000) {
            try await self.fetchViaNWOnce(ip: ip, port: port, domain: domain, path: path)
        }
    }

    private func fetchViaNWOnce(
        ip: String, port: Int, domain: String, path: String
    ) async throws -> NWHTTPResponse {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw LatencyError.invalidInput("port \(port)")
        }
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(
            tlsOptions.securityProtocolOptions, .TLSv12
        )
        // 钉死 ALPN 为 http/1.1：手写 HTTP/1.1 解析器只认 \r\n\r\n 头，
        // 协商出 h2 会永远等不到可解析的响应而超时。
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
        let start = Date()
        let box = NWConnectionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce<NWHTTPResponse>(continuation)
                let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: parameters)
                box.store(connection)
                let recvState = NWHTTPReceiveState(start: start, once: once)
                connection.stateUpdateHandler = { connState in
                    switch connState {
                    case .ready:
                        let request = "GET \(path) HTTP/1.1\r\nHost: \(domain)\r\nUser-Agent: \(self.userAgent)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                            if let error {
                                recvState.finish(throwing: LatencyError.connectionFailed(error.localizedDescription))
                                connection.cancel()
                                return
                            }
                            recvState.receive(connection: connection)
                        })
                    case .failed(let error):
                        recvState.finish(throwing: LatencyError.connectionFailed(error.localizedDescription))
                        connection.cancel()
                    case .cancelled:
                        recvState.finish(throwing: LatencyError.cancelled)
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

    // MARK: 域名服务检查（CFIP 第 1 步）

    /// 检查该 IP 是否服务此域名。
    /// 先请求 https://IP/__gen204：204 且有 X-G204-Status 即服务；
    /// 403 或响应体含 "error code: 1034" 即 zone1034；
    /// 端点不存在（404 等）时回落 /cdn-cgi/trace：200 且体含 colo= 即服务，
    /// 403 或体含 1034 即 zone1034。
    public func checkServesDomain(
        ip: String,
        port: Int,
        domain: String,
        timeoutMs: Int
    ) async throws -> DomainCheckResult {
        // __gen204：NW 直连，SNI=域名（见文件头）。
        let gen204 = try await fetchViaNW(
            ip: ip, port: port, domain: domain, path: "/__gen204", timeoutMs: timeoutMs
        )
        if gen204.status == 204, gen204.headers["x-g204-status"] != nil {
            // 204 只带 colo（CF-Ray），国家在 trace 的 loc= 里：再取一次 trace
            // 补 country；trace 失败也不影响本次 204 的服务判定（尽力而为）。
            var country: String?
            if let trace = try? await fetchViaNW(
                ip: ip, port: port, domain: domain, path: "/cdn-cgi/trace", timeoutMs: timeoutMs
            ), trace.status == 200, let text = String(data: trace.body, encoding: .utf8) {
                country = LatencyProber.parseTraceBody(text).country
            }
            return DomainCheckResult(
                servesDomain: true, statusCode: gen204.status,
                colo: LatencyProber.coloFromCFRay(gen204.headers["cf-ray"]), country: country
            )
        }
        if gen204.status == 403 || LatencyProber.bodyContains1034(gen204.body) {
            return DomainCheckResult(servesDomain: false, isZone1034: true, statusCode: gen204.status)
        }
        // 204 但无 X-G204-Status：端点行为异常，继续用 trace 复核。

        // /cdn-cgi/trace 回落
        let trace = try await fetchViaNW(
            ip: ip, port: port, domain: domain, path: "/cdn-cgi/trace", timeoutMs: timeoutMs
        )
        if trace.status == 403 || LatencyProber.bodyContains1034(trace.body) {
            return DomainCheckResult(servesDomain: false, isZone1034: true, statusCode: trace.status)
        }
        if trace.status == 200, let text = String(data: trace.body, encoding: .utf8) {
            let fields = LatencyProber.parseTraceBody(text)
            return DomainCheckResult(
                servesDomain: true, statusCode: trace.status,
                colo: fields.colo ?? LatencyProber.coloFromCFRay(trace.headers["cf-ray"]),
                country: fields.country
            )
        }
        return DomainCheckResult(servesDomain: false, statusCode: trace.status)
    }

    static func bodyContains1034(_ body: Data) -> Bool {
        guard let text = String(data: body, encoding: .utf8)?.lowercased() else { return false }
        return text.contains("error code: 1034") || text.contains("error code:1034")
    }

    /// CF-Ray 形如 "<id>-HKG"，后缀即 COLO。
    static func coloFromCFRay(_ cfRay: String?) -> String? {
        guard let cfRay, let dash = cfRay.lastIndex(of: "-") else { return nil }
        let colo = String(cfRay[cfRay.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
        return colo.isEmpty ? nil : colo
    }

    /// 解析 /cdn-cgi/trace 响应体：colo= 行取 COLO，loc= 行取国家。
    static func parseTraceBody(_ text: String) -> (colo: String?, country: String?) {
        var colo: String?
        var country: String?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("colo=") { colo = String(trimmed.dropFirst(5)) }
            if trimmed.hasPrefix("loc=") { country = String(trimmed.dropFirst(4)) }
        }
        return (colo, country)
    }

    // MARK: 延迟测量入口

    /// 按 delayMode 测量延迟。
    /// w204：热连接 generate_204，端点缺失时回落 TLS 并置 endpointMissing。
    public func measureLatency(
        ip: String,
        port: Int,
        domain: String,
        mode: CFIPDelayMode,
        pingTimes: Int,
        timeoutMs: Int
    ) async throws -> LatencyResult {
        switch mode {
        case .tcp:
            let delay = try await tcpAverage(ip: ip, port: port, pingTimes: pingTimes, timeoutMs: timeoutMs)
            return LatencyResult(mode: .tcp, delayMs: delay, tcpLatencyMs: delay)
        case .tls:
            let delay = try await tlsHandshake(ip: ip, port: port, domain: domain, timeoutMs: timeoutMs)
            return LatencyResult(mode: .tls, delayMs: delay)
        case .ttfb:
            return try await ttfb(ip: ip, port: port, domain: domain, timeoutMs: timeoutMs)
        case .w204:
            return try await generate204(ip: ip, port: port, domain: domain, timeoutMs: timeoutMs)
        }
    }

    // MARK: TCP

    /// TCP 建连计时（NWConnection，单次）。
    public func tcpConnect(ip: String, port: Int, timeoutMs: Int) async throws -> Double {
        try await withProbeTimeout(seconds: Double(timeoutMs) / 1000) {
            try await self.tcpConnectOnce(ip: ip, port: port)
        }
    }

    private func tcpConnectOnce(ip: String, port: Int) async throws -> Double {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw LatencyError.invalidInput("port \(port)")
        }
        let start = Date()
        let box = NWConnectionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce<Double>(continuation)
                let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
                if bypassProxy { NetworkBypass.apply(to: parameters) }
                let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: parameters)
                box.store(connection)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.resume(returning: Date().timeIntervalSince(start) * 1000)
                        connection.cancel()
                    case .failed(let error):
                        once.resume(throwing: LatencyError.connectionFailed(error.localizedDescription))
                        connection.cancel()
                    case .cancelled:
                        once.resume(throwing: LatencyError.cancelled)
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

    /// pingTimes 次 TCP 建连，跳过首个样本（上游 SkipFirstLatency=true）后取均值。
    private func tcpAverage(ip: String, port: Int, pingTimes: Int, timeoutMs: Int) async throws -> Double {
        let times = max(1, pingTimes)
        var samples: [Double] = []
        for index in 0..<times {
            let sample = try await tcpConnect(ip: ip, port: port, timeoutMs: timeoutMs)
            if index == 0, times > 1 { continue }
            samples.append(sample)
        }
        guard !samples.isEmpty else { throw LatencyError.timeout }
        return samples.reduce(0, +) / Double(samples.count)
    }

    // MARK: TLS

    /// TLS 握手计时（NWConnection tls，SNI=domain，最低 TLS 1.2，
    /// 不校验证书链——上游默认 verify_tls_certificate=false，只测握手耗时）。
    public func tlsHandshake(ip: String, port: Int, domain: String, timeoutMs: Int) async throws -> Double {
        try await withProbeTimeout(seconds: Double(timeoutMs) / 1000) {
            try await self.tlsHandshakeOnce(ip: ip, port: port, domain: domain)
        }
    }

    private func tlsHandshakeOnce(ip: String, port: Int, domain: String) async throws -> Double {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw LatencyError.invalidInput("port \(port)")
        }
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(
            tlsOptions.securityProtocolOptions, .TLSv12
        )
        // 钉死 ALPN 为 http/1.1（与 fetchViaNWOnce 同理：不钉死可能协商出 h2）。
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
            { _, _, complete in
                // IP 直连不校验证书链（上游默认 verify_tls_certificate=false）；
                // 此处调用方恒为 IP 直连，直接接受，只测握手耗时。
                complete(true)
            },
            .main
        )
        let parameters = NWParameters(tls: tlsOptions)
        if bypassProxy { NetworkBypass.apply(to: parameters) }
        let start = Date()
        let box = NWConnectionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce<Double>(continuation)
                let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: parameters)
                box.store(connection)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.resume(returning: Date().timeIntervalSince(start) * 1000)
                        connection.cancel()
                    case .failed(let error):
                        once.resume(throwing: LatencyError.tlsFailed(error.localizedDescription))
                        connection.cancel()
                    case .cancelled:
                        once.resume(throwing: LatencyError.cancelled)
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

    // MARK: TTFB

    /// TTFB：NW 直连 /cdn-cgi/trace 取首字节（SNI=域名，见文件头）。
    public func ttfb(ip: String, port: Int, domain: String, timeoutMs: Int) async throws -> LatencyResult {
        let response = try await fetchViaNW(
            ip: ip, port: port, domain: domain, path: "/cdn-cgi/trace", timeoutMs: timeoutMs
        )
        if response.status == 403 || LatencyProber.bodyContains1034(response.body) {
            throw LatencyError.zone1034
        }
        let fields = String(data: response.body, encoding: .utf8)
            .map { LatencyProber.parseTraceBody($0) }
        return LatencyResult(
            mode: .ttfb, delayMs: response.firstByteMs ?? Double(timeoutMs),
            colo: fields?.colo ?? LatencyProber.coloFromCFRay(response.headers["cf-ray"]),
            country: fields?.country,
            statusCode: response.status, traceLatencyMs: response.firstByteMs
        )
    }

    // MARK: generate_204（热连接）

    /// w204：NW 直连 __gen204，SNI=域名（见文件头）。
    /// 预热与正式各是一次新 NW 连接（URLSession 的热连接复用不再适用），
    /// 正式延迟含 TLS 握手耗时；响应头含 X-G204-Status 才算有效，
    /// 无则回落 TLS 握手计时，并置 endpointMissing=true。
    public func generate204(ip: String, port: Int, domain: String, timeoutMs: Int) async throws -> LatencyResult {
        // 预热：丢弃计时与结果。
        _ = try? await fetchViaNW(ip: ip, port: port, domain: domain, path: "/__gen204", timeoutMs: timeoutMs)

        let start = Date()
        let response = try await fetchViaNW(ip: ip, port: port, domain: domain, path: "/__gen204", timeoutMs: timeoutMs)
        let delayMs = Date().timeIntervalSince(start) * 1000
        if response.status == 403 {
            throw LatencyError.zone1034
        }
        guard response.headers["x-g204-status"] != nil else {
            // 端点缺失：回落 TLS 握手计时。
            let tlsMs = try await tlsHandshake(ip: ip, port: port, domain: domain, timeoutMs: timeoutMs)
            return LatencyResult(
                mode: .w204, delayMs: tlsMs,
                colo: LatencyProber.coloFromCFRay(response.headers["cf-ray"]),
                statusCode: response.status, endpointMissing: true
            )
        }
        return LatencyResult(
            mode: .w204, delayMs: delayMs,
            colo: LatencyProber.coloFromCFRay(response.headers["cf-ray"]),
            statusCode: response.status, endpointMissing: false
        )
    }
}

