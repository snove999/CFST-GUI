// DoHService.swift
// DoH 查询：POST https://dns.alidns.com/dns-query，
// Content-Type: application/dns-message，A / AAAA 并行、IPv4 优先，
// 失败回退系统 DNS，超时 4s，响应上限 64KB。
//
// ECH 说明：ECH（Encrypted ClientHello）域名 cloudflare-ech.com 的配置
// 在上游由 DoH 的 HTTPS RR 自动获取；iOS 上不自造 ECH 实现——
// URLSession 默认 TLS 已由系统管理，ECH 由系统 / Cloudflare 侧协商，
// 本 App 不直接构造或解析 ECHConfigList。

import Foundation

public enum DoHError: Error, LocalizedError {
    case invalidHostname
    case timeout
    case responseTooLarge
    case badResponse(String)
    case noAnswer

    public var errorDescription: String? {
        switch self {
        case .invalidHostname: return "DoH：域名非法"
        case .timeout: return "DoH 查询超时（4s）"
        case .responseTooLarge: return "DoH 响应超过 64KB 上限"
        case .badResponse(let m): return "DoH 响应异常：\(m)"
        case .noAnswer: return "DoH 无解析结果"
        }
    }
}

/// DoH 解析结果：IPv4 / IPv6 地址列表（IPv4 在前）。
public struct DoHResult: Sendable {
    public var hostname: String
    public var ipv4: [String]
    public var ipv6: [String]
    /// true 表示走了系统 DNS 回退（DoH 失败时）。
    public var fellBackToSystemDNS: Bool

    public var allAddresses: [String] { ipv4 + ipv6 }
    public var firstAddress: String? { allAddresses.first }
}

public actor DoHService {

    public static let shared = DoHService()

    public static let endpoint = URL(string: "https://dns.alidns.com/dns-query")!
    public static let timeout: TimeInterval = 4
    public static let maxResponseBytes = 64 * 1024

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.timeout
        config.timeoutIntervalForResource = Self.timeout
        self.session = URLSession(configuration: config)
    }

    /// 查域名：A 与 AAAA 并行查询，IPv4 优先返回。
    /// 一类成功、一类失败时保留成功的那类，不整体丢掉；
    /// 两类都失败时回退系统 DNS（getaddrinfo）；回退也失败才抛错。
    public func resolve(hostname: String) async throws -> DoHResult {
        let name = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 253,
              name.unicodeScalars.allSatisfy({ $0.isASCII }),
              name.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 })
        else { throw DoHError.invalidHostname }
        do {
            async let v4 = query(hostname: name, type: .a)
            async let v6 = query(hostname: name, type: .aaaa)
            var ipv4: [String] = []
            var ipv6: [String] = []
            var lastError: Error?
            do { ipv4 = try await v4 } catch { lastError = error }
            do { ipv6 = try await v6 } catch { lastError = error }
            guard !ipv4.isEmpty || !ipv6.isEmpty else {
                throw lastError ?? DoHError.noAnswer
            }
            return DoHResult(hostname: name, ipv4: ipv4, ipv6: ipv6, fellBackToSystemDNS: false)
        } catch {
            // 失败回退系统 DNS。
            let fallback = await systemResolve(hostname: name)
            guard !fallback.ipv4.isEmpty || !fallback.ipv6.isEmpty else { throw error }
            return DoHResult(
                hostname: name, ipv4: fallback.ipv4, ipv6: fallback.ipv6,
                fellBackToSystemDNS: true
            )
        }
    }

    /// 单类型 DoH 查询（DNS wire format over HTTPS）。
    public func query(hostname: String, type: DNSRecordType) async throws -> [String] {
        let (queryData, queryID) = buildQuery(hostname: hostname, type: type)
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = queryData
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw DoHError.timeout
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw DoHError.badResponse("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard data.count <= Self.maxResponseBytes else { throw DoHError.responseTooLarge }
        return try parseAnswers(data, expectedType: type, expectedID: queryID)
    }

    // MARK: - DNS wire format（最小实现：header + 1 question + A/AAAA answer）

    public enum DNSRecordType: UInt16, Sendable {
        case a = 1
        case aaaa = 28
    }

    /// 构造查询报文，返回（报文，随机 ID）。标签长度按 UTF-8 字节数写，
    /// 不是字符数；调用方已保证域名全 ASCII、每段 1-63 字节。
    private func buildQuery(hostname: String, type: DNSRecordType) -> (Data, UInt16) {
        var data = Data()
        func u16(_ v: UInt16) {
            var v = v.bigEndian
            data.append(Data(bytes: &v, count: 2))
        }
        let queryID = UInt16.random(in: 1...UInt16.max)
        u16(queryID)                           // ID
        u16(0x0100)                            // flags：RD
        u16(1)                                 // QDCOUNT
        u16(0); u16(0); u16(0)                 // AN/NS/ARCOUNT
        for label in hostname.split(separator: ".") {
            let bytes = Data(label.utf8)
            data.append(UInt8(bytes.count))
            data.append(bytes)
        }
        data.append(0)                         // 根标签
        u16(type.rawValue)                     // QTYPE
        u16(1)                                 // QCLASS IN
        return (data, queryID)
    }

    private func parseAnswers(_ data: Data, expectedType: DNSRecordType, expectedID: UInt16) throws -> [String] {
        guard data.count >= 12 else { throw DoHError.badResponse("响应过短") }
        let bytes = [UInt8](data)
        func u16(_ offset: Int) -> UInt16 {
            (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        }
        // 响应头校验：ID 必须是我们发出去的那个，TC（截断）位不能置位，
        // RCODE 非 0 说明服务器拒绝/无此域名，都不算有效答案。
        guard u16(0) == expectedID else { throw DoHError.badResponse("响应 ID 不匹配") }
        let flags = u16(2)
        guard flags & 0x0200 == 0 else { throw DoHError.badResponse("响应被截断（TC)") }
        let rcode = flags & 0x000F
        guard rcode == 0 else { throw DoHError.badResponse("服务器返回 RCODE \(rcode)") }
        let qdCount = Int(u16(4))
        let anCount = Int(u16(6))
        var offset = 12
        // 跳过 question 段。
        for _ in 0..<qdCount {
            offset = try skipName(bytes, offset)
            guard offset + 4 <= bytes.count else { throw DoHError.badResponse("question 截断") }
            offset += 4
        }
        var results = [String]()
        for _ in 0..<anCount {
            offset = try skipName(bytes, offset)
            guard offset + 10 <= bytes.count else { throw DoHError.badResponse("answer 截断") }
            let type = u16(offset)
            let rdLength = Int(u16(offset + 8))
            let rdataStart = offset + 10
            guard rdataStart + rdLength <= bytes.count else {
                throw DoHError.badResponse("rdata 截断")
            }
            if type == expectedType.rawValue {
                if type == 1, rdLength == 4 {
                    results.append(bytes[rdataStart..<rdataStart + 4].map(String.init).joined(separator: "."))
                } else if type == 28, rdLength == 16 {
                    let raw = Data(bytes[rdataStart..<rdataStart + 16])
                    results.append(ipv6String(raw))
                }
            }
            offset = rdataStart + rdLength
        }
        return results
    }

    /// 跳过 DNS 名字（含压缩指针 0xC0），返回名字后的偏移。
    /// 指针成环时抛错：已访问位置集合 + 步数上限，畸形响应不能无限循环。
    private func skipName(_ bytes: [UInt8], _ offset: Int) throws -> Int {
        var pos = offset
        var jumped = false
        var end = offset
        var visited = Set<Int>()
        var steps = 0
        while pos < bytes.count {
            guard visited.insert(pos).inserted else {
                throw DoHError.badResponse("压缩指针成环")
            }
            steps += 1
            guard steps <= bytes.count + 1 else {
                throw DoHError.badResponse("名字过长")
            }
            let length = Int(bytes[pos])
            if length == 0 {
                if !jumped { end = pos + 1 }
                return end
            }
            if (length & 0xC0) == 0xC0 {
                guard pos + 1 < bytes.count else { throw DoHError.badResponse("压缩指针截断") }
                let target = ((length & 0x3F) << 8) | Int(bytes[pos + 1])
                if !jumped { end = pos + 2 }
                pos = target
                jumped = true
            } else {
                pos += 1 + length
            }
        }
        throw DoHError.badResponse("名字截断")
    }

    private func ipv6String(_ data: Data) -> String {
        var groups = [String]()
        for i in stride(from: 0, to: 16, by: 2) {
            let value = (UInt16(data[i]) << 8) | UInt16(data[i + 1])
            groups.append(String(value, radix: 16))
        }
        // 最小压缩：不做全量 :: 压缩，保留完整 8 组（解析用足够，显示可再格式化）。
        return groups.joined(separator: ":")
    }

    // MARK: - 系统 DNS 回退（getaddrinfo）

    /// 系统 DNS 回退：getaddrinfo 是阻塞调用，放 detached 任务里跑，
    /// 不占 actor 的执行器，免得一个慢查询堵住后续 DoH 调用。
    private func systemResolve(hostname: String) async -> (ipv4: [String], ipv6: [String]) {
        await Task.detached { Self.systemResolveSync(hostname: hostname) }.value
    }

    private static func systemResolveSync(hostname: String) -> (ipv4: [String], ipv6: [String]) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = hostname.withCString { cHostname in
            getaddrinfo(cHostname, nil, &hints, &result)
        }
        guard status == 0, let head = result else { return ([], []) }
        defer { freeaddrinfo(head) }
        var ipv4 = [String]()
        var ipv6 = [String]()
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let node = cursor {
            let addr = node.pointee.ai_addr
            if node.pointee.ai_family == AF_INET, let addr {
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN))
                let bytes4 = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                ipv4.append(String(decoding: bytes4, as: UTF8.self))
            } else if node.pointee.ai_family == AF_INET6, let addr {
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN))
                let bytes6 = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                ipv6.append(String(decoding: bytes6, as: UTF8.self))
            }
            cursor = node.pointee.ai_next
        }
        return (ipv4, ipv6)
    }
}
