// ColoDictionary.swift
// COLO 词典：内置 25 个真实 IATA 码（含城市/国家/地区）。
// CF-Ray 解析 colo；可选从 Cloudflare 拉取更新，失败保留内置。
//
// 注意：https://api.cloudflare.com/local-ip-ranges.csv 返回的是
// Cloudflare IP 段 CSV，不含 COLO 名称映射，因此拉取只能作为
// “源可达/内容变化”的校验信号，不能据此新增 COLO 条目；
// 内置词典是唯一可信来源，拉取失败时原样保留内置词典。

import Foundation

/// COLO 条目。
public struct ColoEntry: Sendable, Equatable {
    public var code: String      // IATA 码，如 HKG
    public var city: String      // 城市英文名
    public var country: String   // 国家/地区英文名
    public var region: String    // 大区，如 Asia / North America / Europe

    public init(code: String, city: String, country: String, region: String) {
        self.code = code; self.city = city; self.country = country; self.region = region
    }
}

public enum ColoDictionary {

    /// 内置 25 个 IATA 码。均为真实存在的机场代码与对应城市，
    /// 覆盖 Cloudflare 常见节点城市；未收录的码查不到时返回 nil，不编造。
    public static let builtin: [String: ColoEntry] = {
        var dict = [String: ColoEntry]()
        let entries = [
            ColoEntry(code: "HKG", city: "Hong Kong", country: "Hong Kong", region: "Asia"),
            ColoEntry(code: "NRT", city: "Tokyo", country: "Japan", region: "Asia"),
            ColoEntry(code: "KIX", city: "Osaka", country: "Japan", region: "Asia"),
            ColoEntry(code: "SIN", city: "Singapore", country: "Singapore", region: "Asia"),
            ColoEntry(code: "ICN", city: "Seoul", country: "South Korea", region: "Asia"),
            ColoEntry(code: "TPE", city: "Taipei", country: "Taiwan", region: "Asia"),
            ColoEntry(code: "BOM", city: "Mumbai", country: "India", region: "Asia"),
            ColoEntry(code: "DEL", city: "New Delhi", country: "India", region: "Asia"),
            ColoEntry(code: "DXB", city: "Dubai", country: "United Arab Emirates", region: "Asia"),
            ColoEntry(code: "LAX", city: "Los Angeles", country: "United States", region: "North America"),
            ColoEntry(code: "SFO", city: "San Francisco", country: "United States", region: "North America"),
            ColoEntry(code: "SEA", city: "Seattle", country: "United States", region: "North America"),
            ColoEntry(code: "ORD", city: "Chicago", country: "United States", region: "North America"),
            ColoEntry(code: "JFK", city: "New York", country: "United States", region: "North America"),
            ColoEntry(code: "ATL", city: "Atlanta", country: "United States", region: "North America"),
            ColoEntry(code: "DFW", city: "Dallas", country: "United States", region: "North America"),
            ColoEntry(code: "MIA", city: "Miami", country: "United States", region: "North America"),
            ColoEntry(code: "LHR", city: "London", country: "United Kingdom", region: "Europe"),
            ColoEntry(code: "FRA", city: "Frankfurt", country: "Germany", region: "Europe"),
            ColoEntry(code: "AMS", city: "Amsterdam", country: "Netherlands", region: "Europe"),
            ColoEntry(code: "CDG", city: "Paris", country: "France", region: "Europe"),
            ColoEntry(code: "MAD", city: "Madrid", country: "Spain", region: "Europe"),
            ColoEntry(code: "SYD", city: "Sydney", country: "Australia", region: "Oceania"),
            ColoEntry(code: "MEL", city: "Melbourne", country: "Australia", region: "Oceania"),
            ColoEntry(code: "GRU", city: "São Paulo", country: "Brazil", region: "South America"),
        ]
        for entry in entries { dict[entry.code] = entry }
        return dict
    }()

    /// 查 COLO 码（大小写不敏感），内置词典没有返回 nil。
    public static func lookup(_ code: String) -> ColoEntry? {
        builtin[code.uppercased()]
    }

    /// CF-Ray 解析 colo。CF-Ray 格式为 <hex>-<COLO>，
    /// 如 "8a1b2c3d4e5f6789-HKG"，colo 是最后一个 "-" 后的 3 字母码。
    /// 形如 "HKG" 本身（无横线）也接受。解析不到返回 nil。
    public static func colo(fromCFRay ray: String) -> String? {
        let trimmed = ray.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let suffix: String
        if let dash = trimmed.lastIndex(of: "-") {
            suffix = String(trimmed[trimmed.index(after: dash)...])
        } else {
            suffix = trimmed
        }
        let code = suffix.uppercased()
        guard code.count == 3, code.allSatisfy({ $0.isLetter }) else { return nil }
        return code
    }

    /// CF-Ray 解析并查词典，返回条目；码不在内置词典时返回 nil。
    public static func entry(fromCFRay ray: String) -> ColoEntry? {
        guard let code = colo(fromCFRay: ray) else { return nil }
        return lookup(code)
    }

    // MARK: - 可选更新

    public static let updateSourceURL = URL(string: "https://api.cloudflare.com/local-ip-ranges.csv")!

    public struct UpdateResult: Sendable {
        /// 拉取是否成功（HTTP 200 且拿到非空内容）。
        public var fetched: Bool
        /// 源内容字节数；失败为 0。
        public var bytes: Int
        /// 说明：该 CSV 不含 COLO 映射，词典本身未变。
        public var note: String
    }

    /// 尝试拉取更新源。成功只证明源可达且内容非空；因该 CSV 不含
    /// COLO 名称映射，不会据此修改内置词典。任何失败都返回
    /// fetched=false 并保留内置词典，不抛错。
    public static func tryUpdate() async -> UpdateResult {
        var request = URLRequest(url: updateSourceURL)
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty else {
                return UpdateResult(
                    fetched: false, bytes: 0,
                    note: "更新源不可用，保留内置 COLO 词典"
                )
            }
            return UpdateResult(
                fetched: true, bytes: data.count,
                note: "源已拉取（\(data.count) 字节）；该 CSV 为 IP 段列表、不含 COLO 映射，内置词典未变"
            )
        } catch {
            return UpdateResult(
                fetched: false, bytes: 0,
                note: "更新拉取失败（\(error.localizedDescription)），保留内置 COLO 词典"
            )
        }
    }
}
