// LatencyProber.swift
// CFST-GUI iOS — 延迟探测（TCP / TLS / TTFB / generate_204）
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation, Network, Security），无第三方库。
//
// 证书校验说明（重要）：
// - 对 IP 字面量直连时，SNI 设为用户域名；证书链按该域名的 SSL 策略评估
//   （SecPolicyCreateSSL + SecTrustEvaluateWithError），最低 TLS 1.2。
//   只有评估通过才接受；不全局关闭校验，不接受任意证书。
// - 上游 CFST-GUI 默认 verify_tls_certificate=false（不校验）；
//   本实现按任务要求改为校验（CFIP 亦为 TLS on），属有意的更严格选择。
// - 连域名本身（非 IP）时走系统默认校验。
// - NWConnection TLS 用 sec_protocol_options_set_tls_server_name 设 SNI，
//   并用 sec_protocol_options_set_verify_block 以域名策略评估信任链。
// - COLO 不设独立 Trace 阶段：从 CF-Ray 响应头（后缀）或
//   /cdn-cgi/trace 响应体（colo= 行）解析；国家取 loc= 行。

import Foundation
import Network
import Security

// MARK: - 错误与结果

public enum LatencyError: Error, Sendable {
    case timeout
    case connectionFailed(String)
    case tlsFailed(String)
    case httpFailed(Int)
    case endpointMissing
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

// MARK: - IP 直连的证书校验代理

/// URLSession 任务级证书校验代理。
/// - 目标为 IP 字面量且 SNI 为用户域名时：按该域名的 SSL 策略评估证书链，
///   通过才接受；失败则取消挑战（不降级、不放行）。
/// - 目标为域名本身时：走系统默认处理。
final class IPTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let sniDomain: String
    private let isIPLiteral: Bool

    init(sniDomain: String, isIPLiteral: Bool) {
        self.sniDomain = sniDomain
        self.isIPLiteral = isIPLiteral
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard isIPLiteral else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let policy = SecPolicyCreateSSL(true, sniDomain as CFString)
        SecTrustSetPolicies(trust, policy)
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

// MARK: - 延迟探测器

/// 延迟探测器。仅持有不可变共享会话；每次探测的状态都在方法局部，
/// 故标记 @unchecked Sendable（跨 TaskGroup 任务共享调用）。
public final class LatencyProber: @unchecked Sendable {
    private let userAgent = "CFST-GUI-iOS/1.0"

    public init() {}

    // MARK: 会话

    /// IP 直连会话：SNI=域名、最低 TLS 1.2、域名策略校验代理。
    private func ipSession(sniDomain: String, isIPLiteral: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        let delegate = IPTrustDelegate(sniDomain: sniDomain, isIPLiteral: isIPLiteral)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    /// 对 IP 的请求：https://IP/path，Host 头为域名。
    private func ipRequest(ip: String, port: Int, path: String, domain: String) -> URLRequest? {
        let host = ip.contains(":") ? "[\(ip)]" : ip
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port == 443 ? nil : port
        components.path = path
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(domain, forHTTPHeaderField: "Host")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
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
        let session = ipSession(sniDomain: domain, isIPLiteral: true)
        defer { session.invalidateAndCancel() }
        let timeoutSeconds = Double(timeoutMs) / 1000

        // __gen204
        if let request = ipRequest(ip: ip, port: port, path: "/__gen204", domain: domain) {
            let (status, headers, body) = try await fetchOnce(
                session: session, request: request, timeoutSeconds: timeoutSeconds
            )
            if status == 204, headers["x-g204-status"] != nil {
                return DomainCheckResult(
                    servesDomain: true, statusCode: status,
                    colo: LatencyProber.coloFromCFRay(headers["cf-ray"]), country: nil
                )
            }
            if status == 403 || LatencyProber.bodyContains1034(body) {
                return DomainCheckResult(servesDomain: false, isZone1034: true, statusCode: status)
            }
            if status == 204 {
                // 204 但无 X-G204-Status：端点行为异常，继续用 trace 复核。
            }
        }

        // /cdn-cgi/trace 回落
        guard let traceRequest = ipRequest(ip: ip, port: port, path: "/cdn-cgi/trace", domain: domain) else {
            throw LatencyError.invalidInput(ip)
        }
        let (status, headers, body) = try await fetchOnce(
            session: session, request: traceRequest, timeoutSeconds: timeoutSeconds
        )
        if status == 403 || LatencyProber.bodyContains1034(body) {
            return DomainCheckResult(servesDomain: false, isZone1034: true, statusCode: status)
        }
        if status == 200, let text = String(data: body, encoding: .utf8) {
            let fields = LatencyProber.parseTraceBody(text)
            return DomainCheckResult(
                servesDomain: true, statusCode: status,
                colo: fields.colo ?? LatencyProber.coloFromCFRay(headers["cf-ray"]),
                country: fields.country
            )
        }
        return DomainCheckResult(servesDomain: false, statusCode: status)
    }

    private func fetchOnce(
        session: URLSession, request: URLRequest, timeoutSeconds: Double
    ) async throws -> (status: Int, headers: [String: String], body: Data) {
        var timedRequest = request
        timedRequest.timeoutInterval = timeoutSeconds
        let finalRequest = timedRequest
        let (data, response) = try await withProbeTimeout(seconds: timeoutSeconds) {
            try await session.data(for: finalRequest)
        }
        guard let http = response as? HTTPURLResponse else {
            throw LatencyError.httpFailed(-1)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headers[key.lowercased()] = value
            }
        }
        return (http.statusCode, headers, data)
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
                let connection = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: .tcp)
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
    /// verify block 按域名 SSL 策略评估证书链；评估失败即拒绝连接）。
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
        domain.withCString { cString in
            sec_protocol_options_set_tls_server_name(
                tlsOptions.securityProtocolOptions, cString
            )
        }
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, trust, complete in
                // 仅当目标为 IP 字面量且 SNI 为用户域名时，才按该域名评估证书链；
                // 此处调用方恒为 IP 直连，故直接按域名策略评估，不放行任意证书。
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, domain as CFString)
                SecTrustSetPolicies(secTrust, policy)
                complete(SecTrustEvaluateWithError(secTrust, nil))
            },
            .main
        )
        let parameters = NWParameters(tls: tlsOptions)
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

    /// TTFB：对 https://IP/cdn-cgi/trace 取首字节（Host=domain，IP 直连校验同上）。
    /// 会话代理即 TTFBProbe 本身：同时处理证书挑战（域名策略）与首字节回调。
    public func ttfb(ip: String, port: Int, domain: String, timeoutMs: Int) async throws -> LatencyResult {
        guard var request = ipRequest(ip: ip, port: port, path: "/cdn-cgi/trace", domain: domain) else {
            throw LatencyError.invalidInput(ip)
        }
        request.timeoutInterval = Double(timeoutMs) / 1000
        let start = Date()
        let probe = TTFBProbe(request: request, start: start, sniDomain: domain)
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: config, delegate: probe, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let firstByte = try await withProbeTimeout(seconds: Double(timeoutMs) / 1000) {
            try await probe.run(session: session)
        }
        if firstByte.status == 403 || firstByte.bodyContains1034 {
            throw LatencyError.zone1034
        }
        return LatencyResult(
            mode: .ttfb, delayMs: firstByte.delayMs,
            colo: firstByte.colo, country: firstByte.country,
            statusCode: firstByte.status, traceLatencyMs: firstByte.delayMs
        )
    }

    // MARK: generate_204（热连接）

    /// w204：同一 URLSession 先发一次预热请求丢弃计时（热连接），
    /// 再发正式请求计时。响应头含 X-G204-Status 才算有效；
    /// 无则回落 TLS 握手计时，并置 endpointMissing=true。
    public func generate204(ip: String, port: Int, domain: String, timeoutMs: Int) async throws -> LatencyResult {
        let session = ipSession(sniDomain: domain, isIPLiteral: true)
        defer { session.invalidateAndCancel() }
        guard let request = ipRequest(ip: ip, port: port, path: "/__gen204", domain: domain) else {
            throw LatencyError.invalidInput(ip)
        }
        let timeoutSeconds = Double(timeoutMs) / 1000

        // 预热：丢弃计时与结果，只为复用同一热连接。
        _ = try? await fetchOnce(session: session, request: request, timeoutSeconds: timeoutSeconds)

        let start = Date()
        let (status, headers, _) = try await fetchOnce(session: session, request: request, timeoutSeconds: timeoutSeconds)
        let delayMs = Date().timeIntervalSince(start) * 1000
        if status == 403 {
            throw LatencyError.zone1034
        }
        guard headers["x-g204-status"] != nil else {
            // 端点缺失：回落 TLS 握手计时。
            let tlsMs = try await tlsHandshake(ip: ip, port: port, domain: domain, timeoutMs: timeoutMs)
            return LatencyResult(
                mode: .w204, delayMs: tlsMs,
                colo: LatencyProber.coloFromCFRay(headers["cf-ray"]),
                statusCode: status, endpointMissing: true
            )
        }
        return LatencyResult(
            mode: .w204, delayMs: delayMs,
            colo: LatencyProber.coloFromCFRay(headers["cf-ray"]),
            statusCode: status, endpointMissing: false
        )
    }
}

// MARK: - TTFB 单次探测（首字节代理）

/// 首字节时间探测：收到响应头即记时，随后继续收 body 用于 1034 复核。
/// 同时处理证书挑战：IP 直连时按 SNI 域名策略评估证书链（与 IPTrustDelegate 同规则）。
private final class TTFBProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Outcome: Sendable {
        var delayMs: Double
        var status: Int
        var colo: String?
        var country: String?
        var bodyContains1034: Bool
    }

    private let request: URLRequest
    private let start: Date
    private let sniDomain: String
    private let lock = NSLock()
    private var outcome: Outcome?
    private var body = Data()
    private var continuation: CheckedContinuation<Outcome, Error>?
    private var dataTask: URLSessionDataTask?

    init(request: URLRequest, start: Date, sniDomain: String) {
        self.request = request
        self.start = start
        self.sniDomain = sniDomain
    }

    func run(session: URLSession) async throws -> Outcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Outcome, Error>) in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                let task = session.dataTask(with: request)
                lock.lock()
                self.dataTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let task = dataTask
            lock.unlock()
            task?.cancel()
        }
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

    // 证书挑战：IP 直连，按 SNI 域名策略评估。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let policy = SecPolicyCreateSSL(true, sniDomain as CFString)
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
        let delayMs = Date().timeIntervalSince(start) * 1000
        if let http = response as? HTTPURLResponse {
            var colo: String?
            if let cfRay = http.value(forHTTPHeaderField: "CF-Ray") {
                colo = LatencyProber.coloFromCFRay(cfRay)
            }
            lock.lock()
            outcome = Outcome(delayMs: delayMs, status: http.statusCode, colo: colo, country: nil, bodyContains1034: false)
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        body.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result = outcome
        let bodyCopy = body
        lock.unlock()
        guard var result else {
            finish(throwing: error ?? LatencyError.httpFailed(-1))
            return
        }
        if let error {
            // 有错误时按失败结算（调用方映射为 timeout）。
            finish(throwing: error)
            return
        }
        if let text = String(data: bodyCopy, encoding: .utf8) {
            let fields = LatencyProber.parseTraceBody(text)
            result.colo = result.colo ?? fields.colo
            result.country = fields.country
            result.bodyContains1034 = LatencyProber.bodyContains1034(bodyCopy)
        }
        finish(returning: result)
    }
}
