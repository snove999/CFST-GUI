// SourceParser.swift
// CFST-GUI iOS — 输入源解析
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation），无第三方库。
//
// 解析规则与上游 domain/sourceparse/sourceparse.go 对齐：
// - 逐行处理：去 BOM、空行跳过；
// - "#" 处理：行内 "#端口"（ip#port）保留端口（如 "1.2.3.4#8443 # 注释"），
//   其余 "#" 起为注释并截断；每行行首 BOM 都去掉；
// - 支持 IPv4 / CIDR、IPv6、ip:port、[ipv6]:port、ip#port、URL 取 host；
// - 域名用系统 DNS 解析（getaddrinfo，异步封装，不阻塞调用方）；
// - 去重、候选池上限截断告警。
// 与上游的差异（iOS 侧明确约定）：
// - IPv4 CIDR 按地址展开；IPv6 CIDR 不展开（地址空间过大），记 invalid 并告警；
// - CIDR 携带端口时端口被忽略、回退全局端口（与上游一致），并告警；
// - 域名解析预算：单次 3s、累计 30s、最多 1024 次查询（上游 DefaultLookupTimeout /
//   DefaultResolveDuration 及预算推导的下限）；超预算的域名记 invalid，解析继续。

import Foundation

// MARK: - 解析结果

/// 解析结果。
public struct SourceParseResult: Sendable {
    public var valid: [SourceEntry]
    public var invalid: [String]
    public var warnings: [String]
    /// 是否因达到 pool 上限而截断。
    public var truncated: Bool

    public init(
        valid: [SourceEntry] = [],
        invalid: [String] = [],
        warnings: [String] = [],
        truncated: Bool = false
    ) {
        self.valid = valid
        self.invalid = invalid
        self.warnings = warnings
        self.truncated = truncated
    }
}

// MARK: - 端口选项

public enum SourceParser {
    /// 端口选项：任意（用全局 tcpPort）或固定端口。
    public enum PortOption: Sendable, Equatable, Hashable {
        case any
        case fixed(Int)

        public static let all: [PortOption] = [
            .any, .fixed(443), .fixed(2053), .fixed(2083),
            .fixed(2087), .fixed(2096), .fixed(8443),
        ]

        /// 固定端口号；any 时为 nil（调用方用全局端口）。
        public var portNumber: Int? {
            if case .fixed(let port) = self { return port }
            return nil
        }

        public var label: String {
            switch self {
            case .any: return "任意"
            case .fixed(let port): return "\(port)"
            }
        }
    }

    // MARK: - 入口

    /// 解析 URL / 文件内容 / 手动输入文本。
    /// - Parameters:
    ///   - text: 原始文本（BOM 会被去除）。
    ///   - defaultPort: 未指定端口时生效的端口（通常取 ProbeConfig.tcpPort）。
    ///   - poolLimit: 候选池上限，默认 65536（上游 DefaultSourcePoolLimit）。
    ///   - origin: 记入 SourceEntry.origin，如 "file" / "url" / "manual"。
    public static func parse(
        _ text: String,
        defaultPort: Int? = nil,
        poolLimit: Int = 65536,
        origin: String? = nil
    ) async -> SourceParseResult {
        let stripped = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let lines = stripped
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var result = SourceParseResult()
        var seenKeys = Set<String>()
        var invalidSeen = Set<String>()
        var domainCache: [String: [String]] = [:]
        var domainLookups = 0
        let domainLookupBudget = 1024
        let resolveDeadline = Date().addingTimeInterval(30)
        var lookupBudgetExceeded = false
        var resolveBudgetExceeded = false
        var ambiguousIPv6PortWarned = false

        func addInvalid(_ token: String) {
            let token = token.trimmingCharacters(in: .whitespaces)
            guard !token.isEmpty, invalidSeen.insert(token).inserted else { return }
            result.invalid.append(token)
        }

        func addEntry(ip: String, port: Int?) {
            let entry = SourceEntry(ip: ip, port: port, origin: origin)
            let key = entry.dedupKey(defaultPort: defaultPort ?? 0)
            guard seenKeys.insert(key).inserted else { return }
            if result.valid.count >= poolLimit {
                if !result.truncated {
                    result.truncated = true
                    result.warnings.append("候选池超过上限 \(poolLimit) 条，已截断；请缩小输入范围。")
                }
                return
            }
            result.valid.append(entry)
        }

        for rawLine in lines {
            if result.truncated { break }
            guard let cleaned = cleanLine(rawLine), !cleaned.isEmpty else { continue }
            // 每行提取（用户 2026-12-10 03:00）：只从本行里找 IP 和端口，
            // 不跨行配对。规则：
            // 1) 本行有 ip:port / [ipv6]:port，直接取全部，忽略本行其他裸 IP
            //    （如 OTC 第 6 列出口 IP，避免把出口 IP 再配一个端口算成新条目）；
            // 2) 本行没有 ip:port，取第一个裸 IP，再在本行找端口
            //    （端口不一定在 IP 后面，如 "1.2.3.4,8443" / "8443,1.2.3.4"），
            //    找不到就补默认端口（默认 443）；
            // 3) 本行没有 IP，走原来的域名 / CIDR / URL 逻辑。
            if let ipEntries = extractLineIPs(cleaned, defaultPort: defaultPort) {
                for (ip, port) in ipEntries {
                    if let normalized = normalizeIP(ip) {
                        addEntry(ip: normalized, port: port)
                    }
                }
                // 显式 ip:port 不应吞掉同行 CIDR：同行如有 CIDR 也展开。
                for token in cleaned.components(separatedBy: CharacterSet(charactersIn: ",; \t")) {
                    let candidate = token.trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    guard candidate.contains("/"), normalizeIPToken(candidate) != nil else { continue }
                    let cidrWarnings = handleCIDR(
                        candidate, port: nil,
                        isFull: { result.valid.count >= poolLimit || result.truncated },
                        addEntry: addEntry, addInvalid: addInvalid
                    )
                    result.warnings.append(contentsOf: cidrWarnings)
                }
                continue
            }
            let (line, linePort, lineWarning) = extractLinePort(cleaned)
            if let lineWarning { result.warnings.append(lineWarning) }

            // URL：取 host 后继续按 token 处理。
            let token: String
            var tokenPort = linePort
            if line.contains("://"), let url = URL(string: line), let host = url.host, !host.isEmpty {
                token = host
                if let urlPort = url.port { tokenPort = urlPort }
            } else {
                token = line
            }

            // CIDR（IPv4 展开；IPv6 不展开）。
            if token.contains("/") {
                let cidrWarnings = handleCIDR(
                    token, port: tokenPort,
                    isFull: { result.valid.count >= poolLimit || result.truncated },
                    addEntry: addEntry, addInvalid: addInvalid
                )
                result.warnings.append(contentsOf: cidrWarnings)
                continue
            }

            // 无括号 IPv6:端口歧义（如 2001:db8::1:8443）：无法区分是压缩
            // IPv6 还是裸写的 IPv6:端口，不猜，跳过；IPv6 带端口只认 [ipv6]:port。
            if isAmbiguousUnbracketedIPv6Port(token) {
                addInvalid(token)
                if !ambiguousIPv6PortWarned {
                    ambiguousIPv6PortWarned = true
                    result.warnings.append("IPv6 带端口请用 [ipv6]:port 形式（如 [2001:db8::1]:8443），无括号写法无法区分地址与端口，已跳过。")
                }
                continue
            }

            // IP 字面量。
            if let normalized = normalizeIP(token) {
                addEntry(ip: normalized, port: tokenPort)
                continue
            }

            // 域名：系统 DNS 解析（带预算）。
            if isValidDomain(token) {
                if let cached = domainCache[token] {
                    for ip in cached { addEntry(ip: ip, port: tokenPort) }
                    if cached.isEmpty { addInvalid(token) }
                    continue
                }
                if domainLookups >= domainLookupBudget {
                    lookupBudgetExceeded = true
                    addInvalid(token)
                    continue
                }
                if Date() >= resolveDeadline {
                    resolveBudgetExceeded = true
                    addInvalid(token)
                    continue
                }
                domainLookups += 1
                let ips = await resolveHost(token, timeoutSeconds: 3)
                domainCache[token] = ips
                if ips.isEmpty {
                    addInvalid(token)
                } else {
                    for ip in ips { addEntry(ip: ip, port: tokenPort) }
                }
                continue
            }

            // 既不是 IP/CIDR 也不是合法域名。
            addInvalid(token)
        }

        if lookupBudgetExceeded {
            result.warnings.append("输入源域名解析次数达到上限 \(domainLookupBudget)，剩余域名已跳过。")
        }
        if resolveBudgetExceeded {
            result.warnings.append("输入源域名解析累计耗时超过 30 秒上限，剩余域名已跳过。")
        }
        return result
    }

    // MARK: - 行清洗与端口提取

    /// 去注释与行首 BOM（每行都去，不只文本开头）。
    /// "#端口" 标记：# 后 1-5 位数字、其后为空白 / # / 行尾时保留到端口为止
    ///（如 "1.2.3.4#8443 # 注释" 保留 "1.2.3.4#8443"，不再丢端口）；
    /// 其余 "#" 起截断。返回 nil 表示空行/纯注释行。
    static func cleanLine(_ line: String) -> String? {
        var value = line.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("\u{FEFF}") {
            value = String(value.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !value.isEmpty else { return nil }
        var index = value.startIndex
        while index < value.endIndex {
            guard let hash = value[index...].firstIndex(of: "#") else { break }
            let after = value[value.index(after: hash)...]
            let digits = after.prefix(while: { $0.isNumber })
            if !digits.isEmpty, digits.count <= 5, parsePort(String(digits)) != nil {
                let rest = after.dropFirst(digits.count)
                if rest.isEmpty || rest.first == "#" || rest.first?.isWhitespace == true {
                    let kept = String(value[..<value.index(after.startIndex, offsetBy: digits.count)])
                        .trimmingCharacters(in: .whitespaces)
                    return kept.isEmpty ? nil : kept
                }
            }
            index = value.index(after: hash)
        }
        if let hash = value.firstIndex(of: "#") {
            value = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
        }
        return value.isEmpty ? nil : value
    }

    /// 是否为 "host#端口" 形式（# 后 1-5 位数字，# 前无其他 #）。
    static func hasTerminalHashPort(_ value: String) -> Bool {
        guard let hash = value.lastIndex(of: "#") else { return false }
        let suffix = value[value.index(after: hash)...]
        let prefix = value[..<hash]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber }), suffix.count <= 5,
              !prefix.isEmpty, !prefix.contains("#") else { return false }
        return parsePort(String(suffix)) != nil
    }

    /// 从一行提取端口，返回（剩余 token、端口、告警）。
    /// 顺序：URL 已在外层处理；此处处理 ip#port、[ipv6]:port、ip:port、CIDR:port。
    static func extractLinePort(_ line: String) -> (String, Int?, String?) {
        let value = line.trimmingCharacters(in: .whitespaces)

        // ip#port（CIDR#port 走 CIDR 分支，端口忽略并告警）。
        if hasTerminalHashPort(value), let hash = value.lastIndex(of: "#") {
            let host = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
            let portText = String(value[value.index(after: hash)...])
            if let port = parsePort(portText) {
                if host.contains("/") {
                    return (host, nil, "CIDR 输入暂不支持携带端口，已回退全局测速端口。")
                }
                return (host, port, nil)
            }
        }

        // [ipv6]:port
        if value.hasPrefix("[") {
            if let close = value.firstIndex(of: "]") {
                let host = String(value[value.index(after: value.startIndex)..<close])
                let rest = String(value[value.index(after: close)...])
                if rest.hasPrefix(":"), let port = parsePort(String(rest.dropFirst())) {
                    return (host, port, nil)
                }
                return (host, nil, nil)
            }
            return (value, nil, nil)
        }

        // CIDR:port（冒号后端口）：端口忽略并告警。
        if value.contains("/"), let colon = value.lastIndex(of: ":") {
            let suffix = String(value[value.index(after: colon)...])
            let head = String(value[..<colon])
            if parsePort(suffix) != nil, normalizeIPToken(head) != nil, head.contains("/") {
                return (head, nil, "CIDR 输入暂不支持携带端口，已回退全局测速端口。")
            }
        }

        // ip:port（仅一个冒号的 IPv4/host 形式）。
        if value.filter({ $0 == ":" }).count == 1, let colon = value.lastIndex(of: ":") {
            let host = String(value[..<colon])
            let portText = String(value[value.index(after: colon)...])
            if let port = parsePort(portText), !host.isEmpty {
                return (host, port, nil)
            }
        }

        return (value, nil, nil)
    }

    /// 每行提取 IP 和端口。有 IP 返回条目，无 IP 返回 nil（调用方走域名/CIDR/URL）。
    /// 显式 ip:port 优先；无显式端口时取第一个裸 IP + 本行独立端口 token，找不到补默认端口。
    static func extractLineIPs(_ line: String, defaultPort: Int?) -> [(ip: String, port: Int?)]? {
        // 1) 显式 ip:port：IPv4:port 与 [IPv6]:port，用正则在整行里找，
        //    覆盖 CSV、空格、JSON、URL 里的形式。
        var explicit: [(String, Int?)] = []
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^0-9.])(\d{1,3}(?:\.\d{1,3}){3}):(\d{1,5})(?![0-9.])"#) {
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let ipRange = Range(match.range(at: 1), in: line),
                      let portRange = Range(match.range(at: 2), in: line),
                      let port = parsePort(String(line[portRange])),
                      ipv4Value(String(line[ipRange])) != nil else { continue }
                explicit.append((String(line[ipRange]), port))
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"\[([0-9A-Fa-f:]+)\]:(\d{1,5})(?![0-9.])"#) {
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let ipRange = Range(match.range(at: 1), in: line),
                      let portRange = Range(match.range(at: 2), in: line),
                      let port = parsePort(String(line[portRange])),
                      isIPv6(String(line[ipRange])) else { continue }
                explicit.append((String(line[ipRange]).lowercased(), port))
            }
        }
        if !explicit.isEmpty { return explicit }

        // 2) 无显式端口：取第一个裸 IP（IPv4 / IPv6，含 ip#port 形式）。
        let tokens = line.components(separatedBy: CharacterSet(charactersIn: ",; \t"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var bareIP: String?
        for token in tokens {
            var candidate = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if let eq = candidate.lastIndex(of: "=") {
                candidate = String(candidate[candidate.index(after: eq)...])
            }
            if candidate.lowercased().hasPrefix("ip:") {
                candidate = String(candidate.dropFirst(3))
            }
            guard !candidate.contains("/") else { continue }
            if hasTerminalHashPort(candidate) {
                let (host, port, _) = extractLinePort(candidate)
                if normalizeIP(host) != nil, port != nil {
                    return [(host, port)]
                }
            }
            if let normalized = normalizeIP(candidate) {
                bareIP = normalized
                break
            }
        }
        guard let bareIP else { return nil }

        // 3) 本行找端口：独立纯数字 token（逗号/空格/分号/= 分隔）。
        //    "AS906" 不是纯数字、"151.8ms" 不是纯数字，都不会被误当端口。
        let port = line.components(separatedBy: CharacterSet(charactersIn: ",; \t="))
            .compactMap { parsePort($0) }.first
        return [(bareIP, port ?? defaultPort ?? 443)]
    }

    static func parsePort(_ text: String) -> Int? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy({ $0.isNumber }), let port = Int(text),
              port > 0, port <= 65535 else { return nil }
        return port
    }

    // MARK: - CIDR

    /// 展开 IPv4 CIDR；IPv6 CIDR 不展开。返回本次产生的告警。
    /// isFull 由调用方提供（避免闭包与 inout 同时访问同一结果）。
    static func handleCIDR(
        _ token: String,
        port: Int?,
        isFull: () -> Bool,
        addEntry: (String, Int?) -> Void,
        addInvalid: (String) -> Void
    ) -> [String] {
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]) else {
            addInvalid(token)
            return []
        }
        let base = String(parts[0])
        // IPv6 CIDR：不展开。
        if base.contains(":") {
            if isIPv6(base), prefix >= 0, prefix <= 128 {
                addInvalid(token)
                return ["IPv6 CIDR \(token) 不展开，已跳过。"]
            }
            addInvalid(token)
            return []
        }
        guard let baseValue = ipv4Value(base), prefix >= 0, prefix <= 32 else {
            addInvalid(token)
            return []
        }
        let hostBits = 32 - prefix
        // 展开量过大时只取池内剩余名额，其余截断（避免 /0 这类输入撑爆内存）。
        let totalCount = hostBits >= 31 ? Int.max : (1 << hostBits)
        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << hostBits)
        let network = baseValue & mask
        var index = 0
        while index < totalCount {
            if isFull() { break }
            let value = network &+ UInt32(index)
            addEntry(ipv4String(value), port)
            index += 1
        }
        if index < totalCount, !isFull() {
            return ["CIDR \(token) 展开后超过候选池上限，已截断。"]
        }
        return []
    }

    // MARK: - IP 归一化与校验

    /// 归一化 IP 字面量：IPv4 去前导零；IPv6 转小写。CIDR 原样返回归一化地址部分。
    /// 非 IP 返回 nil。无括号 IPv6:端口歧义（如 2001:db8::1:8443）也返回 nil，
    /// 见 isAmbiguousUnbracketedIPv6Port。
    public static func normalizeIP(_ token: String) -> String? {
        let token = token.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !token.isEmpty else { return nil }
        if token.contains("/") {
            return normalizeIPToken(token)
        }
        if isAmbiguousUnbracketedIPv6Port(token) { return nil }
        if let value = ipv4Value(token) { return ipv4String(value) }
        if isIPv6(token) { return token.lowercased() }
        return nil
    }

    /// 无括号 IPv6:端口歧义：token 形如 "<合法 IPv6>:<1-5 位十进制数字>" 时，
    /// 无法区分是压缩 IPv6（如 fe80::1:2）还是裸写的 IPv6:端口
    ///（如 2001:db8::1:8443）；一律不认作裸 IP，IPv6 带端口只认 [ipv6]:port。
    static func isAmbiguousUnbracketedIPv6Port(_ token: String) -> Bool {
        guard let colon = token.lastIndex(of: ":"), colon != token.startIndex else { return false }
        let suffix = token[token.index(after: colon)...]
        guard !suffix.isEmpty, suffix.count <= 5, suffix.allSatisfy({ $0.isNumber }),
              parsePort(String(suffix)) != nil else { return false }
        return isIPv6(String(token[..<colon]))
    }

    /// 与上游 NormalizeIPToken 对应：IP 或 CIDR 归一化。
    static func normalizeIPToken(_ token: String) -> String? {
        let token = token.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if token.contains("/") {
            let parts = token.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
            let base = String(parts[0])
            if base.contains(":") {
                guard isIPv6(base), prefix >= 0, prefix <= 128 else { return nil }
                return "\(base.lowercased())/\(prefix)"
            }
            guard let value = ipv4Value(base), prefix >= 0, prefix <= 32 else { return nil }
            return "\(ipv4String(value))/\(prefix)"
        }
        return normalizeIP(token)
    }

    /// IPv4 转数值；非法返回 nil。
    static func ipv4Value(_ token: String) -> UInt32? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isNumber }),
                  let octet = Int(part), octet >= 0, octet <= 255 else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }

    static func ipv4String(_ value: UInt32) -> String {
        "\(value >> 24 & 0xFF).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    }

    /// IPv6 校验：支持 :: 压缩与末尾内嵌 IPv4（如 ::ffff:1.2.3.4）。
    public static func isIPv6(_ token: String) -> Bool {
        let token = token.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty, !token.contains(" ") else { return false }
        // "::" 最多出现一次。
        let doubleColonParts = token.components(separatedBy: "::")
        guard doubleColonParts.count <= 2 else { return false }
        let hasCompression = doubleColonParts.count == 2

        func groupsValid(_ part: String, allowIPv4Tail: Bool) -> Int? {
            // 返回组数（内嵌 IPv4 计 2 组），非法返回 nil。
            if part.isEmpty { return 0 }
            let groups = part.split(separator: ":", omittingEmptySubsequences: false)
            var count = 0
            for (index, group) in groups.enumerated() {
                let isLast = index == groups.count - 1
                if isLast, allowIPv4Tail, group.contains(".") {
                    guard ipv4Value(String(group)) != nil else { return nil }
                    count += 2
                } else {
                    guard !group.isEmpty, group.count <= 4,
                          group.allSatisfy({ $0.isHexDigit }) else { return nil }
                    count += 1
                }
            }
            return count
        }

        if hasCompression {
            let left = groupsValid(doubleColonParts[0], allowIPv4Tail: false)
            let right = groupsValid(doubleColonParts[1], allowIPv4Tail: true)
            guard let left, let right else { return false }
            // "::" 至少压缩一组，总组数必须小于 8。
            return left + right < 8
        } else {
            guard let count = groupsValid(token, allowIPv4Tail: true) else { return false }
            return count == 8
        }
    }

    // MARK: - 域名

    /// 域名合法性：小写、含点、每标签 1-63 字符（字母数字/连字符，首尾非连字符）、
    /// 顶级域非纯数字、总长 ≤253。
    public static func isValidDomain(_ domain: String) -> Bool {
        let domain = domain.lowercased().trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !domain.isEmpty, domain.count <= 253, domain.contains("."),
              domain.allSatisfy({ $0.isASCII }) else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return false }
        }
        guard let tld = labels.last, !tld.allSatisfy({ $0.isNumber }) else { return false }
        return true
    }

    /// 系统 DNS 解析（getaddrinfo），带超时。失败或超时返回空数组。
    /// 阻塞调用放在 detached 任务里执行，不阻塞调用方。
    static func resolveHost(_ host: String, timeoutSeconds: Double) async -> [String] {
        await withTaskGroup(of: [String].self) { group in
            group.addTask {
                await Task.detached(priority: .userInitiated) { lookupSync(host) }.value
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }

    /// 同步 getaddrinfo 解析（仅在 detached 任务内调用）。
    static func lookupSync(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { hostCString in
            withUnsafePointer(to: &hints) { hintsPtr in
                getaddrinfo(hostCString, nil, hintsPtr, &resultPtr)
            }
        }
        guard status == 0, let head = resultPtr else { return [] }
        defer { freeaddrinfo(head) }
        var ips: [String] = []
        var seen = Set<String>()
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let node = cursor {
            if let sockaddrPtr = node.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let nameStatus = getnameinfo(
                    sockaddrPtr, node.pointee.ai_addrlen,
                    &buffer, socklen_t(buffer.count),
                    nil, 0, NI_NUMERICHOST
                )
                if nameStatus == 0 {
                    let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                    let ip = String(decoding: bytes, as: UTF8.self)
                    if seen.insert(ip).inserted { ips.append(ip) }
                }
            }
            cursor = node.pointee.ai_next
        }
        return ips
    }
}
