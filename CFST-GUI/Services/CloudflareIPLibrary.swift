// CloudflareIPLibrary.swift
// CFST-GUI iOS — Cloudflare 官方 IP 段库与按库采样。
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation），无第三方库。
//
// 段来源：Cloudflare 官方 IP 段列表（cloudflare.com/ips-v4、ips-v6），
// 2026-12-09 抓取，v4 15 条、v6 7 条。段列表以 Bundle 资源文件
// Resources/cloudflare-ips-v4.txt、cloudflare-ips-v6.txt 为准，
// 下面的 Swift 常量只作资源缺失时的回退，两者内容一致。
// 注意：v6 文件最后一行 2c0f:f248::/32 无换行符，复制时保持原样。

import Foundation

// MARK: - IP 库

/// 仅有的两个内置 IP 库。
public enum CloudflareIPLibrary: String, CaseIterable, Identifiable, Sendable {
    case cloudflareIPv4
    case cloudflareIPv6

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cloudflareIPv4: return "Cloudflare IPv4"
        case .cloudflareIPv6: return "Cloudflare IPv6"
        }
    }

    /// Bundle 资源文件名（不含扩展名）。
    public var resourceName: String {
        switch self {
        case .cloudflareIPv4: return "cloudflare-ips-v4"
        case .cloudflareIPv6: return "cloudflare-ips-v6"
        }
    }

    /// 采样结果记入 SourceEntry.origin。
    public var origin: String {
        switch self {
        case .cloudflareIPv4: return "builtin:cloudflare-v4"
        case .cloudflareIPv6: return "builtin:cloudflare-v6"
        }
    }
}

// MARK: - 采样结果

/// 按库采样结果。entries 不足请求数时 note 说明实际采到的数量。
public struct CloudflareIPSample: Sendable {
    public var entries: [SourceEntry]
    public var requested: Int
    public var note: String?

    public init(entries: [SourceEntry], requested: Int, note: String? = nil) {
        self.entries = entries
        self.requested = requested
        self.note = note
    }
}

// MARK: - CIDR 解析

/// 解析后的 CIDR。v4 用 UInt32 存地址，v6 用两个 UInt64 存 128 位地址。
public enum ParsedCIDR: Sendable {
    case v4(base: UInt32, prefix: Int)
    case v6(high: UInt64, low: UInt64, prefix: Int)
}

public enum CloudflareIPLibraryStore {

    // MARK: - 内置常量（Bundle 资源缺失时的回退；与资源文件内容一致）

    /// Cloudflare 官方 IPv4 段，15 条。
    public static let ipv4CIDRs: [String] = [
        "173.245.48.0/20",
        "103.21.244.0/22",
        "103.22.200.0/22",
        "103.31.4.0/22",
        "141.101.64.0/18",
        "108.162.192.0/18",
        "190.93.240.0/20",
        "188.114.96.0/20",
        "197.234.240.0/22",
        "198.41.128.0/17",
        "162.158.0.0/15",
        "104.16.0.0/13",
        "104.24.0.0/14",
        "172.64.0.0/13",
        "131.0.72.0/22",
    ]

    /// Cloudflare 官方 IPv6 段，7 条。
    public static let ipv6CIDRs: [String] = [
        "2400:cb00::/32",
        "2606:4700::/32",
        "2803:f800::/32",
        "2405:b500::/32",
        "2405:8100::/32",
        "2a06:98c0::/29",
        "2c0f:f248::/32",
    ]

    // MARK: - 段列表来源

    /// 该库的内置常量段。
    public static func builtinCIDRs(for library: CloudflareIPLibrary) -> [String] {
        switch library {
        case .cloudflareIPv4: return ipv4CIDRs
        case .cloudflareIPv6: return ipv6CIDRs
        }
    }

    /// 从 Bundle 资源文件读段列表；读不到或文件为空返回 nil（调用方回退到常量）。
    public static func resourceCIDRs(for library: CloudflareIPLibrary) -> [String]? {
        guard let url = Bundle.main.url(forResource: library.resourceName, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines
    }

    /// 该库的段列表：优先 Bundle 资源，缺失时用内置常量回退。
    public static func cidrs(for library: CloudflareIPLibrary) -> [String] {
        resourceCIDRs(for: library) ?? builtinCIDRs(for: library)
    }

    // MARK: - CIDR 解析

    /// 解析 "地址/前缀"。非法返回 nil。
    public static func parseCIDR(_ text: String) -> ParsedCIDR? {
        let parts = text.trimmingCharacters(in: .whitespaces)
            .split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
        let base = String(parts[0])
        if base.contains(":") {
            guard prefix >= 0, prefix <= 128,
                  let (high, low) = parseIPv6(base) else { return nil }
            return .v6(high: high, low: low, prefix: prefix)
        }
        guard prefix >= 0, prefix <= 32,
              let value = SourceParser.ipv4Value(base) else { return nil }
        return .v4(base: value, prefix: prefix)
    }

    /// IPv6 字面量转 (高 64 位，低 64 位)。支持 :: 压缩与末尾内嵌 IPv4。
    /// 非法返回 nil（先经 SourceParser.isIPv6 校验）。
    static func parseIPv6(_ text: String) -> (UInt64, UInt64)? {
        let token = text.lowercased().trimmingCharacters(in: .whitespaces)
        guard SourceParser.isIPv6(token) else { return nil }
        let halves = token.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }

        func parseGroups(_ part: String) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            var out: [UInt16] = []
            for group in part.split(separator: ":") {
                if group.contains(".") {
                    guard let value = SourceParser.ipv4Value(String(group)) else { return nil }
                    out.append(UInt16(value >> 16))
                    out.append(UInt16(value & 0xFFFF))
                } else {
                    guard let value = UInt16(group, radix: 16) else { return nil }
                    out.append(value)
                }
            }
            return out
        }

        guard let left = parseGroups(halves[0]) else { return nil }
        if halves.count == 1 {
            guard left.count == 8 else { return nil }
            return groupsToPair(left)
        }
        guard let right = parseGroups(halves[1]) else { return nil }
        let missing = 8 - left.count - right.count
        guard missing >= 1 else { return nil }
        return groupsToPair(left + [UInt16](repeating: 0, count: missing) + right)
    }

    static func groupsToPair(_ groups: [UInt16]) -> (UInt64, UInt64) {
        var high: UInt64 = 0
        var low: UInt64 = 0
        for i in 0..<4 { high = (high << 16) | UInt64(groups[i]) }
        for i in 4..<8 { low = (low << 16) | UInt64(groups[i]) }
        return (high, low)
    }

    /// 128 位地址转完整 8 组小写十六进制字符串（不压缩）。
    static func ipv6String(high: UInt64, low: UInt64) -> String {
        var groups: [UInt16] = []
        for shift in stride(from: 48, through: 0, by: -16) {
            groups.append(UInt16((high >> shift) & 0xFFFF))
        }
        for shift in stride(from: 48, through: 0, by: -16) {
            groups.append(UInt16((low >> shift) & 0xFFFF))
        }
        return groups.map { String($0, radix: 16) }.joined(separator: ":")
    }

    // MARK: - 按库采样

    /// 按 CIDR 主机数加权随机选段，再随机主机 IP，去重。
    /// - Parameters:
    ///   - library: 采样的库。
    ///   - count: 请求数量。
    ///   - port: 固定端口；nil 时 SourceEntry.port 为 nil（用全局 tcpPort）。
    /// - Returns: 采到的条目（数量不足时只返回实际采到的数量）。
    public static func sample(
        library: CloudflareIPLibrary,
        count: Int,
        port: Int? = nil
    ) -> [SourceEntry] {
        sampleDetailed(library: library, count: count, port: port).entries
    }

    /// 同 sample，另带数量不足时的说明（note 为 nil 表示采满请求数）。
    public static func sampleDetailed(
        library: CloudflareIPLibrary,
        count: Int,
        port: Int? = nil
    ) -> CloudflareIPSample {
        guard count > 0 else {
            return CloudflareIPSample(entries: [], requested: count)
        }
        let parsed = cidrs(for: library).compactMap { parseCIDR($0) }
        guard !parsed.isEmpty else {
            return CloudflareIPSample(
                entries: [], requested: count,
                note: "IP 库 \(library.displayName) 无可用段，未采到 IP。"
            )
        }
        // 权重 = 该段主机数（Double，避免 2^96 这类大数溢出）。
        let weights: [Double] = parsed.map {
            switch $0 {
            case .v4(_, let prefix): return pow(2, Double(32 - prefix))
            case .v6(_, _, let prefix): return pow(2, Double(128 - prefix))
            }
        }
        let totalWeight = weights.reduce(0, +)

        func pickCIDR() -> ParsedCIDR {
            var roll = Double.random(in: 0..<totalWeight)
            for (index, weight) in weights.enumerated() {
                roll -= weight
                if roll <= 0 { return parsed[index] }
            }
            return parsed[parsed.count - 1]
        }

        var seen = Set<String>()
        var entries: [SourceEntry] = []
        // 尝试上限，避免去重碰撞时死循环。
        let maxAttempts = count * 20 + 1000
        var attempts = 0
        while entries.count < count, attempts < maxAttempts {
            attempts += 1
            let ip: String
            switch pickCIDR() {
            case .v4(let base, let prefix):
                let hostBits = 32 - prefix
                let total = UInt64(1) << hostBits
                let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << hostBits)
                let network = base & mask
                var offset = UInt64.random(in: 0..<total)
                // 主机位数 >= 2 时排除网络地址与广播地址；
                // /31 用两个地址，/32 用唯一地址。
                if hostBits >= 2, (offset == 0 || offset == total - 1) { continue }
                ip = SourceParser.ipv4String(network &+ UInt32(offset))
            case .v6(let netHigh, let netLow, let prefix):
                // 随机化前缀之后的所有位，保持前缀位不变。
                let high: UInt64
                let low: UInt64
                if prefix >= 64 {
                    high = netHigh
                    let keep = prefix - 64
                    let mask: UInt64 = keep == 0 ? 0 : (~UInt64(0) << (64 - keep))
                    low = (netLow & mask) | (UInt64.random(in: 0...UInt64.max) & ~mask)
                } else {
                    let mask: UInt64 = prefix == 0 ? 0 : (~UInt64(0) << (64 - prefix))
                    high = (netHigh & mask) | (UInt64.random(in: 0...UInt64.max) & ~mask)
                    low = UInt64.random(in: 0...UInt64.max)
                }
                ip = ipv6String(high: high, low: low)
            }
            guard seen.insert(ip).inserted else { continue }
            entries.append(SourceEntry(ip: ip, port: port, origin: library.origin))
        }

        let note: String? = entries.count < count
            ? "仅采到 \(entries.count) 个（请求 \(count) 个），已返回实际采到的数量。"
            : nil
        return CloudflareIPSample(entries: entries, requested: count, note: note)
    }
}
